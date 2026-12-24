# AeroSLS Phase 5 — Self-Hosted: Capability-Secure Isolation Without a Nested Container Runtime

*A from-scratch microkernel with a working POSIX userland, in-guest networking, and drivers that live outside the kernel. Workloads in the tested QEMU scope are isolated by capability channels.*

> **Claim status:** See [AeroSLS-Marketing-Claims-Ledger.md](AeroSLS-Marketing-Claims-Ledger.md). This announcement describes the tested QEMU milestone. It is not a claim that AeroSLS replaces all container or hypervisor platforms, runs Docker images, or ships certified production drivers.

---

## What Phase 5 is

Phase 5 is the self-hosted milestone: the AeroSLS microkernel boots a cooperating system from a single initrd — no monolithic kernel and no Linux kernel underneath. The tested isolation mechanism is capability-based microkernel isolation, not a nested container runtime.

At boot, the kernel hands control to **five isolated sidecar processes**, each with only the capabilities it was granted:

| Sidecar | Role |
|---|---|
| `init` | Boot orchestration: spawns the system, runs `/etc/init.rc` |
| Device Manager | PCI discovery and device registry |
| Ramdisk driver | Storage service behind the VFS |
| POSIX sidecar | Userland: VFS, fork/exec, applets, interactive shell |
| Network sidecar | Socket service over capability-wired channels |

Every one of them communicates over **kernel capability channels** — a message carries data and rights, and the kernel enforces both. Drivers are not kernel code; they are ordinary isolated processes with a capability contract.

## What actually works today (verified in QEMU)

- **A real POSIX environment** — aerofs VFS on the storage sidecar, `fork`/`exec`, a boot script (`init.rc`) with quotes, escapes, pipes, and `<`/`>` redirects, and a userland of applets (`echo`, `ls`, `cat`, …) ending in an **interactive `sh` shell** on the serial console.
- **Networking end-to-end** — a POSIX→network RPC path wired through capability channels: `NET_INFO` handshake, sockets, bind/listen/accept/connect. `nettest` passes the round-trip in this QEMU test scope.
- **Capability mediation** — syscalls are mediated by per-process capability tables in the tested paths. A process can touch only what it was granted. The boot process is fail-fast: a failed network bring-up aborts the boot script at an explicit gate.
- **Engineering you can verify** — host tests, kernel-linked tests, an integration suite that boots the system under QEMU, and CI source-only guard smokes on every push.

## The claim we can defend

> **In the tested QEMU scope, AeroSLS uses capability-based microkernel isolation for its sidecars and POSIX environment without a Linux kernel or Docker in the trust chain.**

This is an isolation mechanism, not a claim that AeroSLS replaces all container or hypervisor platforms. Do not claim that it runs Docker images or offers production device drivers.

**What we are not claiming (yet):** AeroSLS does not run Docker images. The automated evidence is QEMU-based, and the network and storage drivers are not certified production device drivers. The README has documented real-hardware boot steps, but this announcement does not claim an automated real-hardware test. Do not claim that AeroSLS replaces Kubernetes, Docker, or hypervisors for general production workloads.

## Try it

```bash
make selfhost-bootimage   # build the five sidecars + initrd
make x86-iso              # build the bootable ISO
qemu-system-x86_64 -cdrom sls_operating_system.iso -m 4G -nographic \
    -serial file:/tmp/boot.log
```

Watch `Root filesystem mounted` → `nettest ALL DONE` → `System ready` → a live `$` shell.

## Roadmap to the full claim

1. **Real-hardware validation report** — run the documented real-hardware path and record the result outside QEMU.
2. **Production drivers** — validate NIC and disk drivers beyond the current test scope.
3. **Workload demo** — port a real program onto the POSIX sidecar and show fault isolation in a live demo.

*Phase 5 status: self-hosted system booting in QEMU with POSIX userland and in-guest networking.*
