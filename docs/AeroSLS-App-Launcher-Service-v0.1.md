# AeroSLS App Launcher Service v0.1

**Status:** Design note for review. **No code changes accompany it.** It answers
gap G5 of `docs/AeroSLS-Tenant-Apps-Install-and-Launch-v0.1.md`: "launch
authority is init-only".
**Scope:** One service per partition that holds the authority for
`SYS_SLS_LINUX_SPAWN` (328) and can use it only inside the partition it was
created for, against that partition's frame quota.
**Does not do:** Install bytes (that is `CAT_APP_INSTALL`, verb 6, already
landed on the kernel side), restore a checkpoint, host a GUI, or give a tenant
any new capability.

---

## 0. The decision, in one paragraph

**A tenant launches apps through a launcher process that the system creates in
that tenant's partition, and whose authority is a kernel-owned field, not a
manifest field.** The launcher is a sidecar-shaped process in the tenant's
partition with `sidecar_authority = 1` plus a new descriptor field,
`app_launcher_partition`, that names exactly one partition. `328` is refused
when the caller has no scope, and refused when the child would land anywhere
except the scope. The child is charged to the scope partition's frame quota by
the allocator path that already charges every tenant frame, and the child is a
workload: `sidecar_authority = 0`, no scope, no install verb. A tenant still
cannot create a sidecar, cannot place one in another partition, and cannot widen
its five-cap profile — the kernel checks the launcher's manifest against that
profile rather than trusting it.

---

## 1. Why a service, and why not the two obvious alternatives

| Alternative | What it would take | Why it is refused |
|---|---|---|
| Give tenant sidecars `sidecar_authority = 1` and let them call 328 | Delete one line in `process.c` / change one assignment in `cap.c` | It is the E2 confinement break by definition: the flag is "may create sidecars", and `cap_create_sidecar_in_personality()` mints CAP_MEM over physical memory into the child. A tenant that can call 328 can also call 310 with a crafted manifest. `cap.h` and `process.h` both say the flag must never reach a tenant |
| A new syscall a tenant may call directly, e.g. `SYS_SLS_APP_LAUNCH` | A new number, a new gate, a new wire | The gate would be the same gate. The launcher's value is that ONE process holds the authority, so the policy (quota, count, which apps) sits in one reviewer-readable place, and the kernel can enforce the partition scope on every call. A bare syscall gives the kernel nothing to key on except the caller's partition, which is already `pd->partition_id` — and then the check is one line in a hot path with no room for policy |
| A launcher service (this note) | A new descriptor field, a new manifest record, one new gate branch, one profile check | The authority becomes explicit, scoped and revocable: destroy the launcher, and the partition has no launch authority at all |

The shape follows `kernel.env.catalog`: a process the kernel can identify, a
channel the tenant can reach, and a boundary computed from state the kernel
already verified.

---

## 2. What the launcher is

| Property | Value | Where it comes from |
|---|---|---|
| Kind | A sidecar process (manifest + image), one per partition | Same `cap_create_sidecar()` path every sidecar uses |
| Partition | The tenant's partition; it never leaves it | Kernel, from the create's `target_partition` |
| `sidecar_authority` | 1 | Inherited at create today; unchanged |
| `app_launcher_partition` | The tenant's partition id; **0 means "not a launcher"** | New descriptor field, set by the kernel only |
| Profile | No hardware caps, no install verb, no `163` | The tenant-profile gate it already passes |
| Children | `PROC_PERSONALITY_LINUX` sidecars only, five caps, partition = scope | `328` plus the kernel's profile check (§4.3) |
| Name | `app.launch.<index>`, partition-scoped | The registry resolves it inside the partition, so a tenant in partition 2 cannot name partition 1's launcher |

A launcher is created by the environment manager in `user/init`, the same
`PARTITION_SYSTEM` caller that creates the tenant's sidecars today. The tenant's
POSIX sidecar reaches it over a normal sidecar-to-sidecar channel, because both
live in the same partition and the registry already refuses a cross-partition
name. **No new kernel-brokered service is needed.** The kernel only has to make
the launcher's authority scoped.

> **Why not a kernel-owned name like `kernel.env.catalog`?** A kernel service
> holds kernel state; the launcher holds one process's authority and needs to
> own frames and channels as a process. Making it a kernel service would put a
> sidecar create inside the kernel tick, which `env_manager.rs` already does
> better from init.

---

## 3. The protocol

Four verbs, on the launcher's own channel. The wire shape is a 16-byte header
and a status word, the same discipline `env_catalog.h` uses, so a client can
reuse the parsing rules.

| Verb | No. | Request | Reply | Refusals |
|---|---|---|---|---|
| `APP_LAUNCH` | 1 | `{name_len u8, flags u8, name[]}` | `{pid u32, partition u32, ch_r u16, ch_w u16}` | `NOENT` (no such program in this partition), `PERM` (the caller is not this partition's environment), `EXIST` (the app is already running and the flags did not ask for another instance), `QUOTA` (the placement gate said no), `LIMIT` (the per-partition app cap), `TYPE` (the object is not a `PROGRAM`) |
| `APP_STATUS` | 2 | `{pid u32}` | `{state u8, frames u64}` | `NOENT` |
| `APP_STOP` | 3 | `{pid u32}` | `{ok u8}` | `PERM` (not this launcher's child), `NOENT` |
| `APP_LIST` | 4 | `{page u16}` | `{n u8, [pid, name]}` | — |

**No verb installs.** Install is `CAT_APP_INSTALL` on the catalog channel, and
it writes metadata only. The launcher's `NOENT` for a name covers both "never
installed" and "installed in another partition", for the same reason
`env_catalog.h` gives: a distinct answer would be an existence oracle.

**The launcher's own identity is never on the wire.** `APP_LAUNCH`'s caller is
identified by the channel the sidecar registered with, exactly as
`CAT_QUERY` resolves a uid from `proc_table` — never from a request field.

---

## 4. The authority model

### 4.1 The descriptor field

```
struct ProcessDescriptor {
    ...
    uint32_t app_launcher_partition;  // 0 = not a launcher. Nonzero = the ONE
                                      // partition this process may spawn Linux
                                      // workloads into (328 only). Set by the
                                      // kernel at create from a system-only
                                      // manifest record; never inherited by a
                                      // child; cleared by proc_clear_resume_state()
                                      // on slot reuse.
};
```

Rules, each of which is a test:

1. **Only the kernel sets it.** A manifest record (`SIDECAR_TAG_LAUNCH_SCOPE`)
   is honored only when the creating process is in `PARTITION_SYSTEM` and holds
   `sidecar_authority`. A tenant-side manifest that carries the record is
   refused `CAP_EPERM`, fail closed — not "ignored", because silently dropping
   a requested scope is a caller that thinks it is a launcher and is not.
2. **It is never inherited.** The create path copies `sidecar_authority` to the
   child today; it must NOT copy `app_launcher_partition`. A child of a
   launcher is a workload, not a second launcher.
3. **It is cleared on slot reuse**, next to `sidecar_authority`, for the same
   reason `proc_clear_resume_state()` exists.
4. **It is one partition.** There is no "all partitions" value. A launcher for
   two partitions is two launchers.

### 4.2 The `328` gate

The gate lives inside `cap_create_sidecar_in_personality()`, where the existing
E2 and E4 gates already are, so **no second path** to a Linux child exists.

Order, after the manifest is parsed and the parent resolved:

1. E2 `sidecar_authority` — unchanged.
2. **New: launch scope.** If `parent->app_launcher_partition != 0`:
   - the child's partition is `parent->app_launcher_partition`; a nonzero
     `target_partition` that differs is `CAP_EPERM`;
   - the scope partition must exist and must not be paused (`CAP_EINVAL` /
     `CAP_EPERM`, by name);
   - the personality must be `PROC_PERSONALITY_LINUX`; anything else is
     `CAP_EPERM` (a launcher launches apps, not sidecars).
3. E4 `target_partition` rules — unchanged for every caller without a scope,
   which is every caller today.
4. Tenant hardware-cap refusal, keyed on `child_partition` — unchanged.
5. **New: the tenant profile check** (§4.3).

A caller with a scope is a *tenant* caller for every purpose below this point:
it cannot hand its child a hardware cap, it cannot place outside its scope, and
its child is charged to the scope partition.

### 4.3 The kernel checks the launcher's manifest

Today the tenant profile is a promise made by `user/init/src/posix_manifest.rs`
— five caps, no hardware. The launcher builds its child's manifest, so a
compromised launcher would be trusted to keep that promise. It must not be.

When `parent->app_launcher_partition != 0`, the create path validates the
manifest's cap list against the compiled tenant profile **in the kernel**:

- `n_caps == 5`;
- the five are exactly: the budget MEM cap, the console CHAN cap, the own
  ramdisk CHAN cap, `kernel.net.socket`, `kernel.env.catalog`;
- any other cap, any duplicate, any hardware kind, or an `ARGENV` record that
  names a different partition, is `CAP_EPERM` with the offending index.

This is one function, `cap_manifest_matches_tenant_profile()`, and it is the
single place the profile stops being a convention. It also means the profile
can be widened later in one place, with one test.

### 4.4 Quota

| Charge | Where it lands | Enforced by |
|---|---|---|
| Child image frames | The scope partition | `allocate_physical_ram_frame_for_partition(child_partition)` — already the allocator's own quota check |
| Child stack and syscall stack | The scope partition | Same allocator; `alloc_proc_syscall_stack(child_partition)` in `process.c` |
| The launcher's own frames | The scope partition | The normal create it went through |
| The per-partition app cap | Counted by the launcher, refused `LIMIT` | Launcher policy, not a kernel quota |

Two rules the design fixes here:

1. **The launcher may not spend another partition's quota.** Because
   `child_partition` is the scope, the allocator's existing
   `allocate_physical_ram_frame_for_partition()` charges the right partition and
   denies the frame that would exceed it. No new counter.
2. **Ask before spending.** The launcher calls
   `SYS_SLS_PLACEMENT_CAN_HOLD` (327) with `frames = image + stack + syscall
   stack` before the first frame is taken, and refuses `QUOTA` with nothing
   allocated. 327 is gated on `sidecar_authority`, which the launcher holds, and
   it answers about the caller's own partition when `target_partition` is 0 —
   which is the scope. A NO is a named refusal, not a mid-create `ENOMEM`.

---

## 5. What must change in `kernel/cap.c`

Every item is a change to existing code; no new syscall number, no new kernel
service.

1. **Manifest record.** Add `SIDECAR_TAG_LAUNCH_SCOPE` to the TLV parser
   (`cap_create_sidecar_in_personality()`'s record switch), with a
   `uint32_t launch_scope` in `struct SidecarManifest`. The parse is unchanged in
   shape: a 4-byte record, last-wins, refused on any other length.
2. **System-only acceptance.** After the E2 authority gate, refuse
   `CAP_EPERM` when a scope was requested by a creator that is not
   `PARTITION_SYSTEM`'s tree. This is the same shape as E4's "only
   PARTITION_SYSTEM may place a sidecar into another partition".
3. **Add the scope branch** (§4.2 step 2) to
   `cap_create_sidecar_in_personality()`, immediately after the E2 gate and
   before the E4 `target_partition` block.
4. **Set the descriptor field** where the child's descriptor is filled
   (`pd->sidecar_authority = 1` is the line today): add
   `pd->app_launcher_partition = m.launch_scope;` and assert it is 0 for every
   child of a launcher by simply not copying it.
5. **Add `cap_manifest_matches_tenant_profile()`** (§4.3) and call it from the
   scope branch. It reads only `m.caps[]` and the tenant constants, so it is
   host-testable.
6. **`sys_sls_linux_spawn()` (328's entry)** is unchanged: it already delegates
   to the create that will hold the gate. Add only a comment that the scope is
   checked inside, because the whole point of the earlier E7 increment was that
   310 and 328 differ in one argument.
7. **`sys_sls_placement_can_hold()`** must also answer for a launcher caller
   whose `target_partition` is 0 — it already does, via
   `caller->partition_id`. Add a scope check: if the caller has a scope and its
   `target_partition` is nonzero and differs, answer 0 ("cannot hold") rather
   than placing. Denial, not error, for the reason the function's own comment
   gives.

**What `cap.c` must NOT change:** the E2 gate itself; the E4 rules for callers
without a scope; the hardware-cap refusal; the frame-charging path. A diff that
touches any of those is answering a different question.

---

## 6. What must change in `kernel/process.c`

`process.c` owns the OTHER spawn path — `program_spawn()` /
`program_spawn_common()` for `SYS_SLS_PROGRAM_SPAWN` (163) — and the child
descriptor fields that `cap.c` does not write.

1. **`sidecar_authority = 0` stays.** Both `process_create()` and
   `program_spawn_common()` set it to 0, and that is correct for a launched
   workload. No change, but a test must pin it for a `328` child too, because
   the create path INHERITS the flag from the parent and the launcher holds it.
2. **`app_launcher_partition = 0` for every launched child.** Add the field to
   the descriptor initialisation in `program_spawn_common()` (and wherever
   `cap.c` fills the Linux child) so a recycled slot cannot carry one.
3. **The create path's inheritance line must be conditional.** In
   `cap.c`'s step 7 the child inherits `sidecar_authority`; when the parent has
   a launch scope the child is a workload, so the child must get
   `sidecar_authority = 0`. This is a `cap.c` line but it is a `process.h`
   contract, which is why it is listed here too: the field's comment must say
   "a launcher's child never inherits this".
4. **`program_spawn_common()`'s name lookup must become partition-scoped** when
   the caller holds a scope. It resolves a `PROGRAM` by name across the whole
   catalog today, and `CAT_APP_INSTALL` deliberately refuses duplicate names
   because of it. With a launcher, the correct lookup is
   `object->partition_id == caller->app_launcher_partition`. Two consequences:
   - `catalog_check_access(uid, name, PERM_EXECUTE)` keeps its own partition
     check, so the change is defense in depth rather than the only gate;
   - a name that exists only in another partition answers "not found", which is
     the same NOENT-not-PERM discipline the catalog surface already keeps.
5. **`spawn_partition_id` must be the scope, not the uid.** Today it is
   `partition_get_for_uid(owner_uid)`, resolved once. For a launcher's child the
   partition is the scope, and deriving it from the uid would let a uid mapped
   to partition 2 launch into partition 2 from a launcher scoped to partition 1.
   Set `spawn_partition_id = launcher_scope ? launcher_scope :
   partition_get_for_uid(owner_uid);`.
6. **163 stays init-only.** The launcher is NOT given `163`; its manifest does
   not carry the authority and its profile check refuses any attempt to add it.
   State this in `process.h`'s comment for `program_spawn()` so the next reader
   does not "helpfully" wire it.

---

## 7. What the launcher cannot do

- **Install.** It has no `CAT_APP_INSTALL`; that verb is on the catalog channel,
  and it stamps from the descriptor.
- **Widen a child's caps.** The kernel checks the child manifest against the
  tenant profile (§4.3).
- **Reach another partition.** Scope, registry resolution, and the child's
  charged partition all name one partition.
- **Launch a sidecar.** The scope branch refuses any personality but Linux.
- **Become a launcher.** `app_launcher_partition` is never inherited, and a
  tenant's manifest cannot request it.
- **Keep authority after teardown.** The field lives on a descriptor; destroy
  the process, and the partition loses launch authority until a system caller
  makes a new one.
- **Restore a checkpoint.** That is `env_ckpt_*` and the app-bundle plan's warm
  class; the launcher starts a cold app.

---

## 8. Verification this design owes

Host-testable in the `cap_create_sidecar_host_test.c` style (the real
`cap.c`, a fake allocator that counts charges per partition):

1. **Scope honored:** a launcher scoped to partition 1 creates a Linux child;
   the child is partition 1, and every frame is charged to partition 1.
2. **Scope refused:** the same launcher names partition 2 → `CAP_EPERM`, and the
   allocator's per-partition charge counters are unchanged (nothing taken).
3. **No scope, no 328:** a tenant sidecar with `sidecar_authority = 1` and
   `app_launcher_partition = 0` is refused `CAP_EPERM`.
4. **No inheritance:** a launcher's child has `sidecar_authority = 0` and
   `app_launcher_partition = 0`.
5. **System-only record:** a partition-1 manifest carrying the launch-scope
   record is refused `CAP_EPERM`; the same record from `PARTITION_SYSTEM` is
   accepted.
6. **Profile check:** a launcher child manifest with a sixth cap, a hardware
   cap, or a duplicate is refused `CAP_EPERM` naming the index; the five-cap
   manifest passes.
7. **Quota:** with the scope partition's quota one frame short, the create is
   refused by the allocator's own denial and the usage counter is unchanged
   after rollback.
8. **327:** a launcher asking about its own partition answers truthfully; one
   asking about a different partition answers 0.
9. **Slot reuse:** a recycled descriptor that was a launcher does not spawn.
10. **`program_spawn`:** scoped lookup refuses another partition's name, and
    `spawn_partition_id` is the scope, not `partition_get_for_uid(uid)`.

Teeth in the house shape: each clause above gets a mutation that must redden it
— delete the scope branch, copy the field at inheritance, drop the profile
call, or restore `partition_get_for_uid`. A guard that cannot be made to fail is
not a guard.

---

## 9. Open decisions

1. **One launcher per partition, or one per environment?** This note says one
   per partition: the authority is the partition's, and a second launcher in
   the same partition would be a second holder of the same authority with no
   added isolation.
2. **The app cap.** `LIMIT` names a number this note does not pick. The natural
   ceiling is the scope partition's frame quota divided by the smallest app,
   but the number should be measured, not guessed.
3. **Who may call `APP_STOP`?** This note says the launcher and the partition's
   own sidecar; a tenant's other processes have no channel to it, so the
   question is mostly whether the environment manager should also be a client.
4. **Does the launcher survive a partition pause?** The scope branch refuses a
   paused partition, so a paused partition cannot launch. Whether a paused
   partition's launcher is suspended or destroyed is a partition-lifecycle
   question, not a launcher one.
