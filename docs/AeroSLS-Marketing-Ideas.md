# AeroSLS Marketing Ideas — Verified Draft

Status date: 2026-12-24

> **Read this first.** This file has been cleaned up. It now separates messages that are supported by repository or live evidence from messages that are planned. Use [AeroSLS-Marketing-Claims-Ledger.md](AeroSLS-Marketing-Claims-Ledger.md) before publishing any claim.

## What AeroSLS is

AeroSLS is a self-contained operating system with a built-in object store, relational database, vector store, web console, REST API, partitions, and POSIX environments.

You can run it on an x86-64 machine or under QEMU. The current production service runs without Docker or Kubernetes.

## Safe positioning

**“The operating system is the platform.”**

Most application stacks need a container runtime, an orchestrator, a database, a web server, and several agents. AeroSLS puts the runtime, storage, database, web console, and isolation controls in one system.

A second safe message is:

**“Built for sites where a full cloud stack is too much.”**

That fits edge sites, branch offices, factories, clinics, and teams that want a small self-contained deployment.

## Use cases that fit today’s evidence

| Use case | Buyer | Why AeroSLS fits today | Proof before a public case study |
| --- | --- | --- | --- |
| Branch or edge appliance | Retail, clinics, factories, remote offices | One system can run an app, serve a web console, store data, and isolate workloads in partitions. | One packaged demo that boots, saves data, and survives a reboot. |
| Regulated or air-gapped on-premise deployment | Hospitals, government, finance, industrial teams | The database, runtime, web server, and isolation are in one system. No external container or database service is required. | Security model note, backup and restore demo, and an honest statement that no certification is claimed. |
| Small VM or container-stack consolidation | Teams running a few internal services | POSIX environments run inside partitions. The built-in database removes a separate database service. | A migration example from one Docker Compose stack to one AeroSLS partition. |
| OEM or software-vendor appliance | Companies that ship software to customer sites | Ship one bootable image with the app, database, web console, and recovery path. | App-bundle demo and an upgrade/rollback demo. |
| Private data and retrieval apps | Teams with local data and search needs | The database and vector store are built in. | A live vector-search and SQL demo. Do not claim a complete LLM gateway or RAG appliance. |

## Safe message pillars

### 1. No Docker or Kubernetes required

**Say:** “Run applications and data on one operating system without Docker or Kubernetes.”

**Evidence:** `deploy/deploy.sh`, `run-cluster.sh`, and the live production check.

**Do not say:** “Replaces Kubernetes everywhere.” Do not compare against large cloud clusters without a fair scope note.

### 2. Built-in data layer

**Say:** “The object store, relational database, and vector store are built into the system.”

**Evidence:** rowstore, SQL, vector, and persistence tests in `tests/`; command reference in `docs/COMMANDS.md`.

**Do not say:** “SQLite-compatible,” “microsecond latency,” “zero-copy,” or “no network hop” until those claims have measured evidence.

### 3. Isolation without a container platform

**Say:** “Partitions, quotas, capabilities, roles, and per-database grants separate workloads and data.”

**Evidence:** partition, tenant, auth, RBAC, and database-grant host tests; `docs/AeroSLS-Threat-Model.md`.

**Do not say:** “Unbreakable,” “certified,” or “99.999% available.”

### 4. POSIX environments inside isolated partitions

**Say:** “Run POSIX environments inside isolated partitions, each with its own console and filesystem.”

**Evidence:** environment creation, console attach, shell surface, durable storage, and checkpoint tests. The live server check on 2026-12-24 created an environment, ran `help`, and printed the builtins and applet list.

**Do not say:** “Runs every Linux program.” The Linux ABI layer is proven only within its documented x86-64 scope.

### 5. Small self-contained deployment

**Say:** “One bootable image, persistent storage, a web console, and a small operational model.”

**Evidence:** single-ISO build and deploy path; production health check.

**Do not say:** “Runs on a Raspberry Pi” or “boots in three seconds on a Pi.” ARM64 and Raspberry Pi support are planned, not proven.

## Planned claims — do not publish yet

| Claim | Status | Why it is held back |
| --- | --- | --- |
| “3–5× faster than QEMU” or any general speed multiplier | Planned | No reproducible end-to-end benchmark in the repository. |
| Raspberry Pi, ARM64, or “runs on any Linux ARM64 host” | Planned | The live build is x86-64. ARM64 userspace is not built. |
| Live mid-instruction migration or zero-downtime failover | Planned | The documented `partition migrate` path is a cold migration that pauses the partition. |
| Built-in LLM gateway, OpenAI-compatible API, Ollama default, or Claude/vLLM routing | Planned | No gateway implementation was found in the checked tree. |
| Complete in-kernel RAG pipeline or air-gapped AI appliance | Planned | The vector store and database exist, but the full model-serving path is not proven. |
| Zero-wait cold starts or pre-warmed VMs | Planned | No evidence found for this wording. |
| Microsecond database access or zero-copy data paths | Planned | The features exist, but the performance claims do not have measured evidence. |
| “SQLite-compatible” database | Planned | No SQLite compatibility test was found. |
| “99.999% availability” | Planned | No availability measurement exists. |
| Runs Windows on a Raspberry Pi | Planned | No ARM64 or Windows support evidence. |

## What is proven about QEMU-SLS performance

### Code size result

In a reproducible QEMU-SLS A/B measurement, removing the software MMU reduced generated host code per guest memory access by **5.41×**:

| Metric | softmmu ON | softmmu OFF |
| --- | --- | --- |
| `CODE` bytes | 43,293 | 8,003 |
| bytes per load | 86 | 16 |

This is a **host code-size result**, not an application speedup. Safe wording:

> “In a reproducible QEMU-SLS A/B test, host code emitted per guest memory access fell from 86 bytes to 16 bytes, a 5.41× reduction.”

### Warm-start result

In the recorded warm-start test, the translation cache was restored from storage across a reboot:

- 8 of 8 translation blocks came from the restored cache.
- Zero blocks were compiled and zero bytes were emitted.
- The cold launch allocated 1,508,448 bytes across 13 calls; the warm launch allocated 1,056 bytes across 4 calls.

Safe wording:

> “In the recorded warm-start test, translation blocks were served from a restored cache and no new translation occurred.”

Keep the test conditions with the claim. Do not turn either result into a general “faster” multiplier.

## Corrected social and web copy

### Short description

> AeroSLS is a self-contained operating system with a built-in database, vector store, web console, partitions, and POSIX environments. Run it without Docker or Kubernetes.

### Hacker News or community post title

> “Show HN: AeroSLS – an operating system with a built-in database, vector store, and POSIX environments”

Do not use “3–5× faster,” “runs on a Pi,” “zero-downtime live migration,” or “built-in LLM gateway” in the title or post until those claims move to **Proven** in the ledger.

### LinkedIn post

> We built AeroSLS around a simple idea: the operating system should carry more of the platform.
>
> AeroSLS includes a persistent object store, relational database, vector store, REST API, web console, partitions, and POSIX environments inside one bootable system. The current deployment runs without Docker or Kubernetes.
>
> We are starting with self-contained edge and on-premise deployments where a full container platform is too much.

### Website feature card copy

**One system, not a stack**

AeroSLS includes the data layer, web console, API, and isolation controls in one bootable operating system.

**Built-in data**

The persistent object store, relational database, and vector store are part of the platform.

**Isolated workloads**

Partitions, quotas, capabilities, roles, and POSIX environments keep workloads and data separate.

**Small operations footprint**

Deploy one bootable image and a persistent storage image. No Docker or Kubernetes is required.

## Demo plan

Build demos only from proven features:

1. Boot the ISO and open the embedded web console.
2. Show the health check and cluster view.
3. Create a partition and a POSIX environment.
4. Run `help`, `ls`, and a simple file command in the POSIX console.
5. Run a SQL query against the built-in database.
6. Insert and search a small vector collection.
7. Restart the service and show that stored data survives.
8. Show cold partition migration and the two-node failover test.

Do not show a Pi, a live migration claim, a built-in LLM gateway, or a speed multiplier until those items have new evidence and ledger entries.

## Objection handling

**“Is this a Kubernetes replacement?”**

AeroSLS is not a replacement for large cloud Kubernetes deployments today. It is a self-contained operating system for smaller edge and on-premise deployments that need local data and isolation without Docker or Kubernetes.

**“Is it Linux compatible?”**

AeroSLS has a Linux ABI compatibility layer validated for a documented x86-64 scope. It does not claim full Linux compatibility or ARM64 support yet.

**“Is the database a SQLite drop-in?”**

AeroSLS has its own built-in relational database with SQL, transactions, indexes, constraints, and journals. Do not call it SQLite-compatible unless compatibility tests are added.

**“Does it have an LLM gateway?”**

Not proven today. The system includes a built-in database and vector store, and agents can wrap an LLM endpoint, but do not claim a built-in multi-provider gateway or a complete RAG appliance.

## Next steps

1. Keep [AeroSLS-Marketing-Claims-Ledger.md](AeroSLS-Marketing-Claims-Ledger.md) current.
2. Record one live demo for the proven feature set.
3. Publish a benchmark and a scope note before any speed claim.
4. Add evidence for ARM64, live migration, or an LLM gateway before using those claims.
5. Review older drafts such as `docs/AeroSLS-Benefits-Use-Cases.md` against the ledger before publication.
