# AeroSLS Marketing Claims Ledger

Status date: 2026-12-24

This ledger separates claims that are proven by the repository or a live check from claims that are planned. Use it before writing public pages, posts, decks, or press releases.

## Status key

- **Proven** — checked in the repository and supported by code, tests, or a live production check.
- **Proven (limited)** — true only within the stated scope. Do not widen the claim without new evidence.
- **Planned** — not proven yet. Do not use in public marketing until the evidence is added here.

## Rules

1. Every public claim must point to a row in this ledger.
2. State the limit when a row says **Proven (limited)**.
3. Do not turn a test result into a broader product claim. For example, a code-size reduction is not an application speedup.
4. Add new evidence to the repository before changing a **Planned** row to **Proven**.
5. Keep planned features in internal planning notes, not in headlines, screenshots, or customer promises.

## Platform and runtime claims

| Public claim | Status | Evidence | Safe public wording and limit |
| --- | --- | --- | --- |
| AeroSLS is a bootable operating system, not a container stack. | Proven | `README.md` build and QEMU boot steps; `deploy/deploy.sh` builds an ISO, boots the cluster, and checks health; live check `https://aerosls.kubeworkz.io/api/health` returned `status: ok` on 2026-12-24. | “AeroSLS is a bootable operating system image with persistent storage.” |
| No Docker or Kubernetes is required to run AeroSLS or the production service. | Proven | `deploy/deploy.sh` starts the kernel and `pm2` app `run-cluster`; `run-cluster.sh`; `README.md` single-ISO boot path. | “Run the system without Docker or Kubernetes.” Do not say it replaces Kubernetes for large cloud platforms. |
| AeroSLS runs without KVM or nested virtualization on the current x86-64 deployment host. | Proven | `deploy/deploy.sh` comments describe the TCG cluster boot and health wait; production deploy passed on the server; `docs/AeroSLS-QEMU-Deployment-Architecture.md`. | “Runs under QEMU TCG without KVM on the current x86-64 host.” This does not claim ARM64 support. |
| Built-in REST API, shell, and embedded web console. | Proven | `net/http.c`, `user/shell.c`, `kernel/webapp_bundle.c`; `tests/webapp_served_check.sh`; `tests/webapp_bundle_guard_check.sh`; deploy log verified all 7 webapp assets. | “Includes a REST API, shell, and embedded web console.” |
| Single-level storage and persistent object catalog. | Proven | `README.md`; `docs/COMMANDS.md` object catalog and storage sections; `tests/persist_partition_host_test.c`, `tests/persist_crash_consistency_host_test.c`. | “Includes a persistent object store built into the operating system.” |
| Built-in relational database with SQL, transactions, indexes, constraints, and journals. | Proven | `tests/rowstore_host_test.c`, `tests/row_index_host_test.c`, `tests/row_constraint_journal_host_test.c`; `tests/sql_exec_host_test.c`, `tests/sql_tx_host_test.c`, and the `sql_*` host tests; `docs/COMMANDS.md` Records, Schema, Transactions, Journaling, and SQL sections. | “Includes a built-in relational database with SQL, transactions, indexes, constraints, and journals.” Do not say “SQLite-compatible” unless compatibility tests are added. |
| Built-in message queues. | Proven (limited) | `docs/COMMANDS.md` Message Queues section; shell commands `mq create`, `mq send`, `mq receive`, `mq list`. No dedicated host test was found in the repository. | Use only after a live check or with the limit stated: “Message queue commands are documented.” |
| Built-in vector store with HNSW indexes and vector joins. | Proven | `tests/vecstore_host_test.c`, `tests/vecstore_search_host_test.c`, `tests/vec_index_host_test.c`, `tests/vec_join_host_test.c`; `docs/COMMANDS.md` Vector Store section. | “Includes a built-in vector store with HNSW indexing and vector joins.” Do not claim a latency number or zero-copy behavior. |
| Multi-tenant partitions with CPU, RAM, disk, and connection quotas. | Proven | `tests/partition_host_test.c`, `tests/partition_conflict_host_test.c`, `tests/tenant_host_test.c`, `tests/persist_partition_host_test.c`; `docs/COMMANDS.md` Partitions and Tenants sections; live server listed partitions and created an environment in partition 2. | “Supports isolated partitions with resource and storage quotas.” |
| Capability-based isolation, RBAC, groups, and database grants. | Proven | `tests/auth_host_test.c`, `tests/rbac_scope_host_test.c`, `tests/database_grant_phase3_host_test.c`, `tests/user_map_identity_host_test.c`; `docs/AeroSLS-Threat-Model.md`; `docs/COMMANDS.md` Security, Group Profiles, Authorization Lists. | “Uses partitions, capabilities, roles, and per-database grants to separate workloads and data.” Do not claim formal security certification. |
| POSIX environments run inside partitions, each with its own console and filesystem. | Proven | `tests/env_create_boot_check.sh`, `tests/env_console_attach_check.sh`, `tests/env_shell_surface_check.sh`, `tests/env_storage_durable_check.sh`, `tests/env_checkpoint_restore_check.sh`; live server check on 2026-12-24 created an environment in partition 2, ran `help`, and saw the builtins and applet list. | “Run POSIX environments inside isolated partitions with their own console.” |
| Linux ABI compatibility layer for the supported x86-64 scope. | Proven (limited) | `docs/AeroSLS-Linux-ABI-Shim-Design-v0.1.md` and its Appendix B limits; `tests/e7_gate_check.sh --live`; `tests/linux_*_host_test.c`; `tests/linux_*_probe_check.sh`; `evidence/e7_*.log` and `evidence/linux_*_boot.log`. | “Has a Linux ABI compatibility layer validated for the documented x86-64 scope and tested workloads.” Do not say “full Linux compatible” or “runs all Linux binaries.” |
| Service registry, workload reconciler, service mesh building blocks, and circuit breakers. | Proven | `tests/service_registry_host_test.c`, `tests/service_mesh_host_test.c`, `tests/workload_reconcile_host_test.c`, `tests/reconcile_ring_concurrency_host_test.c`, `tests/workload_ctx_host_test.c`; `docs/COMMANDS.md` Service Registry, Declarative Workloads, and Circuit Breakers. | “Includes a service registry, workload reconciler, and circuit-breaker primitives.” Do not say it is a full Kubernetes replacement. |
| Cold partition migration, cross-node data movement, partition GC, and two-node failover. | Proven (limited) | `tests/partition_migrate_default_path_host_test.c`, `tests/partition_migrate_phase6_host_test.c`, `tests/failover_2node_live_smoke.sh`, `tests/failover_adoption_live_smoke.sh`, `tests/partition_ownedset_gc_live_smoke.sh`, `tests/partition_reannounce_live_smoke.sh`; `docs/COMMANDS.md` says `partition migrate` is a cold migration that pauses the partition. | “Supports cold partition migration and two-node failover in the tested cluster scope.” Do not say live or zero-downtime migration. |
| Checkpoint and restore, plus durable environment storage. | Proven | `tests/checkpoint_cluster_host_test.c`, `tests/checkpoint_delta_host_test.c`, `tests/checkpoint_recovery_host_test.c`, `tests/env_checkpoint_restore_check.sh`, `tests/env_storage_durable_check.sh`, `tests/persist_crash_consistency_host_test.c`. | “Supports checkpoint and restore and durable environment storage in the tested paths.” |
| Built-in TLS, token authentication, and served web assets verified byte-for-byte. | Proven | `tests/auth_host_test.c`, `tests/tls_platform_host_test.c`, `tests/tls_cert_host_test.c`, `tests/webapp_served_check.sh`; production deploy log shows all 7 webapp assets matched. | “Includes TLS, token authentication, and a verified embedded web console.” |
| App bundle and warm-install path for environments. | Proven (limited) | `tests/app_bundle_*_check.sh`, `tests/app_bundle_*_smoke.sh`, `tests/app_warm_boot_check.sh`, `docs/AeroSLS-App-Bundle-Plan-v0.1.md`. | “Has an app-bundle capture and warm-install path in the tested scope.” Do not call it a general app store. |
| The hybrid ISO is built for BIOS and UEFI boot, with documented real-hardware steps. | Proven (limited) | `README.md` real-hardware and USB sections; `deploy/deploy.sh` builds the ISO. Automated evidence in this repository is QEMU-based, not a real-hardware test lab. | “The ISO is built as a BIOS/UEFI hybrid image, with documented real-hardware steps.” Do not claim certified hardware compatibility. |

## Performance and virtualization claims

| Public claim | Status | Evidence | Safe public wording and limit |
| --- | --- | --- | --- |
| Eliminating QEMU’s software MMU reduces generated host code per guest memory access by 5.41× in the measured A/B. | Proven | `docs/AeroSLS-QEMU-SLS-Claim-Verification-v0.1.md`; `docs/AeroSLS-Marketing-Ideas.md` “Now Defensible Numbers” table: 43,293 to 8,003 `CODE` bytes and 86 to 16 bytes per load, measured at `bebbc6e421df`. | “In a reproducible QEMU-SLS A/B measurement, host code emitted per guest memory access fell from 86 bytes to 16 bytes (5.41×).” This is a code-size result, not an application speedup. |
| Warm start restores the translation cache and avoids recompilation across reboot. | Proven | `docs/AeroSLS-Marketing-Ideas.md` measured warm-start note; `docs/AeroSLS-QEMU-SLS-Phase2-Persistent-Translation-Plan-v0.1.md`; the recorded run shows 8 of 8 translation blocks restored, zero translation, and 1,056 bytes across 4 calls versus 1,508,448 bytes across 13 on a cold launch. | “In the recorded warm-start test, translation blocks came from the restored cache and no new translation occurred.” Keep the measured conditions attached. |
| “3–5× faster” emulation or general speedup. | Planned | No reproducible end-to-end benchmark in this repository; `docs/AeroSLS-Marketing-Ideas.md` says a speed multiplier cannot yet be stated. | Do not publish without a reproducible workload benchmark and a comparison method. |
| Kernel-mode QEMU TCG general availability or cross-architecture production use. | Planned | `docs/AeroSLS-QEMU-SLS-Viability-Analysis.md`; `docs/AeroSLS-QEMU-SLS-Cross-ISA-Repositioning-v0.1.md`; the live deployment is x86-64. | Do not market as a finished general-purpose x86-on-ARM/RISC-V product. Use the measured QEMU-SLS findings only with their scope. |
| Raspberry Pi, ARM64, or “runs on any Linux ARM64 host” support. | Planned | `docs/AeroSLS-Linux-ABI-Shim-Design-v0.1.md` says ARM64 userspace is not built and the live cluster is x86-64; `docs/AeroSLS-Roadmap-2026H2-v0.1.md` lists future targets. | Do not claim Raspberry Pi or ARM64 support. |
| Live mid-instruction migration or zero-downtime failover. | Planned | `docs/COMMANDS.md` documents `partition migrate` as a cold migration that pauses the partition; current tests cover cold migration and tested failover scope. | Do not claim live or zero-downtime migration. |
| “Zero-wait” cold starts or pre-warmed VMs. | Planned | No evidence found for the marketing wording; warm-install and checkpoint paths are different, limited features. | Do not publish without a measured demo and a named feature. |
| Microsecond database access, zero-copy paths, or “no network hop” performance numbers. | Planned | No benchmark evidence found for these claims; the built-in database and vector store are proven, but latency and zero-copy behavior are not. | Say “built in”; do not attach a latency or copy claim. |
| “SQLite-compatible” database. | Planned | The repository documents its own SQL engine and tests; no SQLite compatibility test was found. | Say “built-in relational database with SQL” instead. |
| “99.999% availability.” | Planned | No availability measurement or production SLA evidence. | Do not publish an availability percentage. |

## AI and planned capabilities

| Public claim | Status | Evidence | Safe public wording and limit |
| --- | --- | --- | --- |
| Built-in LLM gateway with OpenAI-compatible API, Ollama by default, or Claude/vLLM routing. | Planned | No gateway implementation was found in the checked tree. `docs/COMMANDS.md` documents agents that wrap an LLM endpoint and optional Ollama embedding calls for the vector store, but not a built-in multi-provider gateway. | Do not claim a built-in LLM gateway, OpenAI-compatible endpoint, or Ollama default. |
| Complete in-kernel RAG pipeline, air-gapped AI appliance. | Planned | Vector store and database are proven; the full gateway and model-serving path is not. | Say “vector store and database are built in.” Do not claim a complete RAG or LLM appliance. |
| AI agents and workflows execute as built-in OS objects. | Proven (limited) | `docs/COMMANDS.md` AI Agents and Workflows sections; agent and workflow shell commands are documented. No dedicated automated agent/workflow test was found in `tests/` during this ledger pass. | Use only after a live demo and a focused test; state “documented commands” until then. |
| Runs Windows on Raspberry Pi. | Planned | No ARM64 or Windows support evidence. | Do not publish. |

## Public docs reviewed (2026-12-24)

- `README.md` — removed the "AI Driven" title claim, the "boots on any modern machine" wording, the fixed boot-time claim, the "full REST API" wording, the real-hardware blanket claim, and the AI query panel wording. Marked RISC-V and ARM64 as experimental targets.
- `docs/AeroSLS-Marketing-Ideas.md` — cleaned and linked to this ledger.
- `docs/AeroSLS-Benefits-Use-Cases.md` — marked concept sections as planned and removed unverified figures and replacement claims.
- `docs/AeroSLS-Phase5-Announcement.md` — narrowed the isolation claim to the tested QEMU scope and removed the container/hypervisor replacement claim.
- `docs/agents-workflows.md` — marked as a planned showcase. Clarified that the LLM path uses an external endpoint, not a built-in gateway.
- `docs/AeroLogix-AeroSLS-Application.md` and `docs/AeroSLS-StoreFlow-Application.md` — marked as internal concepts. Removed pricing, ROI, performance, scale, availability, and production-readiness claims.
- `docs/AeroSLS-Full-Integration.md`, `docs/AeroSLS-Service-Mesh.md`, and `docs/AeroSLS-QEMU-Deployment-Architecture.md` — marked as historical design sketches. Removed zero-copy, nanosecond latency, no-data-loss, and default-server claims.
- `docs/AeroSLS-Control-Plane.md` — kept the existing superseded note and marked `live_migration` as planned only.
- `docs/AeroSLS-VSCode-Extension.md` — marked as planned editor tooling.
- `docs/COMMANDS.md` — clarified that the Navigator AI helper and agent path are not a built-in multi-provider gateway, and marked agent/workflow claims as documented but needing a live demo.

## Evidence gaps to close next

1. End-to-end benchmark for any speed claim, with a copied command and workload.
2. Live demo and test for the agent/workflow path and for message queues.
3. Full Linux ABI scope statement generated from the open rows and tested probes.
4. Real-hardware boot report outside QEMU.
5. Separate evidence for any planned claim before it leaves the **Planned** status.
