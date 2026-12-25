#!/usr/bin/env bash
# tests/env_catalog_broker_check.sh — POSIX-Environments v0.2 §9.1's guard:
# the five wires that make kernel.env.catalog reachable at all, plus the
# boundary that section exists to establish.
#
# ─── Why this exists ──────────────────────────────────────────────────────
# §9.1 answers the project's largest open architectural question with a
# read-only, partition-scoped view of the object catalog, brokered by a
# second kernel-owned service — and then states how that answer is verified:
#
#     "kernel/env_catalog.c compiles into the kernel; the service is
#      registered by cap_create_sidecar() under the kernel-owned name
#      kernel.env.catalog, its kernel slot is skipped by
#      console_service_tick() so CAT_* frames never reach the shared serial
#      transcript, and its tick runs in microkernel_service_poll() beside
#      net_socket_service_tick(). tests/env_catalog_broker_check.sh guards
#      each of those five wires plus the boundary itself."
#
# Each of the five is a WIRE, and wires are exactly what the host test
# cannot see: tests/env_catalog_host_test.c executes all four verbs against
# the real service and would stay green while the service was unregistered,
# never ticked, or having its frames eaten by the console drain — because
# none of those are things a test that calls the tick itself can observe.
# This guard pins the four files that must agree for the verbs to be
# reachable in a boot, then the boundary in the two places that enforce it
# and the one place that proves it.
#
# ─── The clauses ──────────────────────────────────────────────────────────
#   W1. the Makefile compiles kernel/env_catalog.c into the kernel;
#   W2. cap_create_sidecar() REACHES the registration — the two-hop chain
#       (cap_create_sidecar -> cap_create_sidecar_in ->
#       cap_create_sidecar_in_personality) and the register call itself;
#   W3. the arm is gated on the KERNEL-owned name: after the "kernel."
#       branch opens, before the tenant-resolvable registry fallback, and
#       the service answers under that same name in its refusals;
#   W4. console_service_tick() skips the channel's kernel slot — printing a
#       CAT_* frame would leak a tenant's object names onto the shared
#       serial transcript AND steal the frame the tick must answer;
#   W5. the tick runs inside microkernel_service_poll(), after
#       net_socket_service_tick() — the same single-writer context, which
#       is the whole reason this service takes no lock of its own;
#   B1. THE BOUNDARY: every verb is filtered on the partition the channel
#       REGISTERED with (cap.c's pd->partition_id) — as ABSENCE, a foreign
#       entry is skipped rather than denied — and nothing on the wire can
#       move that partition: the only store of a live value is the register
#       argument, and every filter reads e->partition;
#   B2. the boundary's evidence: the host test links the REAL service,
#       pins the indistinguishable-NOENT clause, and is actually built by
#       run_all.sh — a test the runner skips is a boundary guarded by
#       nothing, which is the failure run_all.sh's own header exists for.
#   C1. THE CAP: the tenant manifest names kernel.env.catalog (rights 0x7,
#       counted by n_caps, absent from the SYSTEM profile, pinned by its
#       own test) — the half of reachability that lives in user/;
#   C2. THE CLIENT: proto's CAT_* wire, the four original CatalogOps verbs, the
#       status-word discipline and the rendered refusal, and the chain
#       manifest -> BIB -> boot -> procmgr -> the catalog applet.
#   Q1. THE SQL PATH IS ON THE WIRE: verb 5 and status 5 exist on BOTH
#       sides with the same numbers, the encoder/decoder exist, and the
#       applet grew the `sql` subcommand that makes them reachable — a
#       kernel verb no client can send is §9.1's own failure mode one
#       increment later;
#   Q2. THE ORDER of CAT_QUERY's gates — parse before lookup, lookup inside
#       the registered partition, uid off proc_table, catalog_check_access,
#       and only then execution — each asserted by POSITION inside the
#       QUERY arm, because every one of these properties is a property of
#       WHERE the line sits. A gate moved after execution still compiles
#       and still looks like a gate;
#   Q3. ONE execution site, SIX verbs: exactly one sql_execute() call site,
#       exactly six verbs in the table (the five reads plus the install
#       note's CAT_APP_INSTALL), the unknown-verb refusal intact, and the
#       reply sent at the length the CURSOR wrote (g.off) — the last is the
#       bug this clause set was written beside: sending the pre-fetch `off`
#       hands a client a head that promises rows the bytes do not carry;
#   Q4. THE INSTALL VERB STAMPS, IT DOES NOT ASK: CAT_APP_INSTALL exists on
#       the kernel side, resolves the caller from proc_table, refuses any
#       type but PROGRAM, and stamps partition_id from the channel's own
#       partition — after the identity and type gates, by POSITION, because
#       a gate that moved below the create still compiles and still looks
#       like a gate.
#   Q5. THE TENANT INSTALL ARM: the other half of verb 6, which Q4 does not
#       reach — proto's CAT_APP_INSTALL (6), the PROGRAM type and the 20-byte
#       reply, the encoder, the trait method, the client that sends it and
#       refuses a bad shape BEFORE the round trip, and the applet's `install
#       NAME PAGES` arm that validates its arguments before it asks. A
#       write verb with no client is the same failure as Q1's unreadable
#       SQL path, one increment later: the live guard drives five read
#       verbs and would stay green with the sixth unreachable.
#
# ─── What this guard does NOT do ──────────────────────────────────────────
# It has no live arm: §9.1 names a source guard, and the verbs are executed
# by the host test (C1/C2's applet reaches the wire only in a boot, so they
# are source clauses too). Its teeth ARE proven: tests/
# env_catalog_broker_check_smoke.sh reddens each anchor below on a copy of
# the tree and requires this guard to exit 1 naming the clause it broke —
# so a green run here is a green run whose failure mode has been seen. Each
# anchor is a CODE line rather than a comment (the N12 rule), so prose
# cannot satisfy one.
#
# GUARD-KIND: host (plain bash over the tree; no build, no QEMU).
#
# Exit: 0 if every clause held, 1 if one failed, 2 a precondition missing.
set -u
cd "$(dirname "$0")/.."   # repo root: every path below is repo-relative

ROOT=""
while [ $# -gt 0 ]; do
    case "$1" in
        -*) echo "ABORT: unknown argument '$1' (usage: $0 [ROOT])" >&2; exit 2 ;;
        *)  if [ -n "$ROOT" ]; then
                echo "ABORT: more than one ROOT ('$ROOT' and '$1')" >&2; exit 2
            fi
            ROOT="$1" ;;
    esac
    shift
done
[ -n "$ROOT" ] || ROOT="$(pwd)"

ok()  { echo "ok:   $*"; }
bad() { echo "FAIL: $*"; fail=1; }
fail=0

MKF="$ROOT/Makefile"
CAP="$ROOT/kernel/cap.c"
CONS="$ROOT/kernel/console_service.c"
MMK="$ROOT/kernel/microkernel.c"
ENV="$ROOT/kernel/env_catalog.c"
HDR="$ROOT/kernel/env_catalog.h"
TST="$ROOT/tests/env_catalog_host_test.c"
RUNALL="$ROOT/tests/run_all.sh"
# C1/C2 read the tenant side: the manifest that asks for the channel and
# the client that speaks on it.
MAN="$ROOT/user/init/src/posix_manifest.rs"
PROTO="$ROOT/user/proto/src/lib.rs"
CATOPS="$ROOT/user/proto/src/catalops.rs"
CLIENT="$ROOT/user/sidecar/src/catalog_client.rs"
BOOT="$ROOT/user/sidecar/src/boot.rs"
ENTRY="$ROOT/user/sidecar/src/entry.rs"
APPLETS="$ROOT/user/sidecar/src/applets.rs"
PM="$ROOT/user/procmgr/src/procmgr.rs"

# Precondition: every file the clauses read. Missing is a refusal to
# evaluate (exit 2) — not a pass, and not a finding.
for f in "$MKF" "$CAP" "$CONS" "$MMK" "$ENV" "$HDR" "$TST" "$RUNALL" \
         "$MAN" "$PROTO" "$CATOPS" "$CLIENT" "$BOOT" "$ENTRY" \
         "$APPLETS" "$PM"; do
    [ -f "$f" ] || { echo "ABORT: ${f#"$ROOT"/} missing — the guard cannot be evaluated" >&2; exit 2; }
done

# has <file> <fixed string> — 0 when present. Fixed-string on purpose: every
# anchor below is source text, not a pattern.
has() { grep -qF -- "$2" "$1" 2>/dev/null; }
# hasstr <text> <fixed string> — the same, over an extracted body.
hasstr() { printf '%s\n' "$1" | grep -qF -- "$2" 2>/dev/null; }
# lines <text> <fixed string> — the line number of the first match inside an
# extracted body, or empty. The ordering half of W5.
lines() { printf '%s\n' "$1" | grep -nF -- "$2" 2>/dev/null | head -1 | cut -d: -f1; }
# fn_body <file> <literal first line> — from the line that starts with the
# pattern to the first '^}' at column 0 (the shape every fn in these files has).
fn_body() {
    awk -v pat="$2" 'index($0, pat) == 1 { grab = 1 }
                     grab { print }
                     grab && /^}/ { exit }' "$1"
}
# q_arm <file> — the body of the `case CAT_VERB_QUERY:` arm, from that line
# to the `default:` that follows it. Q2 asserts ORDER inside this slice:
# the whole-file alternatives (fn_body above, or a bare grep) would be
# satisfied by any other verb's identical line, which is precisely the bug
# class an ordering tooth exists to catch.
q_arm() {
    awk 'index($0, "case CAT_VERB_QUERY:") { grab = 1 }
         grab && /^    default:/ { exit }
         grab { print }' "$1"
}
# order_ok <file> <first-fixed-string> <second-fixed-string> — 0 when both
# are present and the first is on an earlier line. The N17b shape: an arm
# that moved out of its branch still compiles, and only its position says so.
order_ok() {
    local a b
    a=$(grep -nF -- "$2" "$1" 2>/dev/null | head -1 | cut -d: -f1)
    b=$(grep -nF -- "$3" "$1" 2>/dev/null | head -1 | cut -d: -f1)
    [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]
}
# clause <mark> <id> <label> — exactly one ok line when nothing under that
# clause failed; the FAIL lines above it already carry the id.
clause() { [ "$fail" -eq "$1" ] && ok "$2. $3"; }

# ── W1. the Makefile compiles the service ────────────────────────────────
# The first wire, and the only one that is invisible to everything else: a
# service that is not compiled cannot be registered, ticked or skipped, and
# no amount of correct source changes that.
c1=$fail
has "$MKF" 'kernel/env_catalog.c' ||
    bad "W1. Makefile: kernel/env_catalog.c is not compiled into the kernel — the service would not exist in a boot"
clause "$c1" W1 "kernel/env_catalog.c is compiled into the kernel"

# ── W2. cap_create_sidecar() reaches the registration ────────────────────
# §9.1 says the service is "registered by cap_create_sidecar()". The work
# is three hops down (cap_create_sidecar -> cap_create_sidecar_in ->
# cap_create_sidecar_in_personality), so the chain is pinned hop by hop as
# well as the register call: breaking any link leaves a service that exists,
# compiles, and is never wired for any environment.
c2=$fail
has "$CAP" 'int cap_create_sidecar(uint32_t parent_pid,' ||
    bad "W2. cap.c: cap_create_sidecar() is gone — there is nothing to reach the registration from"
has "$CAP" 'return cap_create_sidecar_in(parent_pid, manifest, manifest_len,' ||
    bad "W2. cap.c: cap_create_sidecar() no longer delegates to cap_create_sidecar_in() — the chain to the registration is broken"
has "$CAP" 'return cap_create_sidecar_in_personality(parent_pid, manifest, manifest_len,' ||
    bad "W2. cap.c: cap_create_sidecar_in() no longer calls cap_create_sidecar_in_personality(), the function the arm lives in"
has "$CAP" 'env_catalog_service_register(k_rd, k_wr,' ||
    bad "W2. cap.c: the catalog arm no longer registers the channel with the service — an unreachable service no environment could use"
clause "$c2" W2 "cap_create_sidecar() reaches the registration, hop by hop"

# ── W3. the arm is gated on the kernel-owned name ────────────────────────
# "kernel.env.catalog" is kernel-owned, which is the half of the boundary a
# manifest cannot reach: the peer is resolved by the "kernel." branch, never
# by sidecar_registry_resolve(), so no manifest can name another tenant's
# catalog. The ORDER teeth pin the arm where that is true — after the gate
# opens, before the tenant-resolvable fallback — because an arm moved out of
# the branch still compiles and still registers.
c3=$fail
has "$CAP" 'if (sidecar_prefix(sc->peer_name, "kernel.env.catalog")) {' ||
    bad "W3. cap.c: the catalog arm is no longer gated on the kernel-owned name kernel.env.catalog"
order_ok "$CAP" 'if (sidecar_prefix(sc->peer_name, "kernel.")) {' \
                'if (sidecar_prefix(sc->peer_name, "kernel.env.catalog")) {' ||
    bad "W3. cap.c: the catalog arm must sit AFTER the kernel-owned branch opens — outside it, a tenant-resolvable peer could be registered as a catalog"
order_ok "$CAP" 'if (sidecar_prefix(sc->peer_name, "kernel.env.catalog")) {' \
                'uint32_t peer_pid = sidecar_registry_resolve(sc->peer_name,' ||
    bad "W3. cap.c: the catalog arm must sit BEFORE the registry-resolve fallback — a catalog peer resolved through the tenant registry would be a cross-partition channel by name"
has "$ENV" 'refused by kernel.env.catalog' ||
    bad "W3. env_catalog.c: the refusals no longer name the service they come from (the by-name text the guard and the live clause grep)"
clause "$c3" W3 "the arm is gated on kernel.env.catalog, between the kernel-owned gate and the registry fallback, and answers under that name"

# ── W4. console_service_tick() skips the channel's kernel slot ───────────
# CAT_* frames are not console text. Printing them puts a tenant's OBJECT
# NAMES on the shared serial transcript — the leak E6 exists to prevent —
# and, before that, consumes the frame env_catalog_service_tick() must
# answer, so the verb simply never happens. Third exclusion of the shape
# env_console and net_socket already established.
c4=$fail
has "$CONS" '#include "env_catalog.h"' ||
    bad "W4. console_service.c: env_catalog.h is not included — the skip cannot be expressed"
CONS_BODY="$(fn_body "$CONS" 'void console_service_tick(void) {')"
if ! hasstr "$CONS_BODY" 'if (env_catalog_service_kernel_slot((uint16_t)s)) continue;'; then
    bad "W4. console_service_tick() must skip the catalog channel's kernel slot with a continue — CAT_* frames must never reach the shared serial transcript"
fi
clause "$c4" W4 "console_service_tick() skips the catalog channel's kernel slot"

# ── W5. the tick runs in microkernel_service_poll(), beside the others ───
# The service holds no lock of its own because it has exactly one writer:
# this non-IRQ context. A tick called from anywhere else (the timer ISR, a
# syscall) would be a second writer, and a tick left out entirely means a
# registered channel that is never drained — the handshake never answered.
c5=$fail
has "$MMK" '#include "env_catalog.h"' ||
    bad "W5. microkernel.c: env_catalog.h is not included"
POLL="$(fn_body "$MMK" 'void microkernel_service_poll(void) {')"
if ! hasstr "$POLL" 'env_catalog_service_tick();'; then
    bad "W5. microkernel_service_poll() never ticks the catalog service — registered channels would never be drained"
fi
if ! hasstr "$POLL" 'net_socket_service_tick();'; then
    bad "W5. the sibling tick (net_socket_service_tick) is gone from the same poll — the 'beside' half of §9.1's sentence can no longer be true"
fi
a="$(lines "$POLL" 'net_socket_service_tick();')"
b="$(lines "$POLL" 'env_catalog_service_tick();')"
if [ -n "$a" ] && [ -n "$b" ] && [ "$a" -ge "$b" ]; then
    bad "W5. env_catalog_service_tick() must run after net_socket_service_tick() in the same poll (the order §9.1 names)"
fi
clause "$c5" W5 "env_catalog_service_tick() runs in microkernel_service_poll() after net_socket_service_tick()"

# ── B1. THE BOUNDARY: filtered on the registered partition, as absence ───
# The property §9.1 exists to establish, in the two places that enforce it
# and the one that would let the wire move it:
#   - the lookup and the list walk both SKIP a foreign entry (continue, not
#     a refusal), and the count that becomes CAT_LIST's `total` counts with
#     the same predicate — a total that disagreed with the walk would leak
#     how many names a tenant may not see;
#   - the partition comes from the register argument, stored exactly once
#     as a live value (the only other store clears it on release), and
#     every filter reads e->partition — so there is no verb, no frame field
#     and no length a caller could supply to move it;
#   - a foreign name is answered CAT_ERR_NOENT — the SAME refusal a name
#     that never existed gets — while PERM stays reserved for a name that IS
#     in this namespace and is still not served. Two answers, two meanings.
#     A distinct PERM for a foreign name would turn a list call into an
#     existence oracle across the LPAR boundary, which is the whole point.
c6=$fail
has "$ENV" 'if (o->partition_id != partition) continue;' ||
    bad "B1. env_catalog.c: cat_find() no longer skips a foreign-partition entry — a lookup could return another tenant's object"
has "$ENV" 'if (o->partition_id != e->partition) continue;' ||
    bad "B1. env_catalog.c: the CAT_LIST walk no longer skips foreign entries — a foreign NAME would appear in a tenant's listing"
has "$ENV" 'if (o->active && o->partition_id == partition) c++;' ||
    bad "B1. env_catalog.c: cat_partition_count() no longer counts with the same predicate — CAT_LIST's total would disagree with its own walk"
has "$ENV" 'e->partition = partition;' ||
    bad "B1. env_catalog.c: the register argument is no longer what stores the partition — the boundary would have a second source"
NSTORES="$(grep -cF 'e->partition = ' "$ENV" 2>/dev/null)"
if [ "$NSTORES" != "2" ]; then
    bad "B1. env_catalog.c: expected exactly two stores of e->partition (register, and release clearing it), found $NSTORES — a verb that assigned the partition from the frame would move the boundary from the wire"
fi
# Every filter reads the REGISTERED partition: a cat_find()/cat_partition_
# count() called with anything else (cat_buf, a parsed field) is the bug.
for fn in cat_find cat_partition_count; do
    # Definition lines are `static …`; every other mention is a call site or
    # a comment, and every call site must read e->partition.
    stray="$(grep -nF "$fn(" "$ENV" 2>/dev/null | grep -vF 'static ' | grep -vF 'e->partition')"
    if [ -n "$stray" ]; then
        bad "B1. env_catalog.c: $fn() is called with something other than the registered partition — $(printf '%s' "$stray" | head -1)"
    fi
done
ARM="$(grep -A6 -F 'sidecar_prefix(sc->peer_name, "kernel.env.catalog")' "$CAP" 2>/dev/null)"
if ! hasstr "$ARM" 'pd->pid, pd->name'; then
    bad "B1. cap.c: the registration no longer carries the sidecar's pid and name — the refusal could not name its caller"
fi
if ! hasstr "$ARM" 'pd->partition_id,'; then
    bad "B1. cap.c: the catalog arm must read the partition off the process descriptor, not a caller-supplied field"
fi
has "$ENV" 'cat_refuse(e, ty, tag, CAT_ERR_NOENT, 0)' ||
    bad "B1. env_catalog.c: a foreign name is no longer answered CAT_ERR_NOENT — a distinct PERM would confirm the name exists somewhere the caller cannot see"
has "$ENV" 'cat_refuse(e, ty, tag, CAT_ERR_PERM, "SYSTEM_METADATA is not tenant data")' ||
    bad "B1. env_catalog.c: the in-namespace PERM refusal is gone — NOENT and PERM must remain DIFFERENT answers, or both mean nothing"
clause "$c6" B1 "the boundary: filtered on the registered partition as absence, sourced from pd->partition_id, unmovable by the wire"

# ── B2. the boundary's evidence: the host test, and that it is RUN ───────
# §9.1 names the host test as the thing that establishes the property. Three
# things must hold for that to be true: it links the REAL service (not a
# reimplementation), it pins the clause that makes the boundary a security
# property rather than a bug report, and run_all.sh's glob actually reaches
# it — a test with no extractable 'gcc' line is SKIPped by name, silently,
# and the boundary would then be guarded by nothing at all.
c7=$fail
has "$TST" 'kernel/env_catalog.c' ||
    bad "B2. the host test must link the REAL kernel/env_catalog.c, not a reimplementation of the service under test"
has "$TST" 'THE TWO ANSWERS ARE INDISTINGUISHABLE' ||
    bad "B2. the host test no longer pins the indistinguishable-NOENT clause — the property §9.1 exists to establish would be unasserted"
has "$TST" 'THE BOUNDARY:' ||
    bad "B2. the host test no longer carries a named BOUNDARY clause"
if ! grep -qE '\* +gcc ' "$TST" 2>/dev/null; then
    bad "B2. the host test has no '* gcc …' build line for run_all.sh to extract — the runner would SKIP it with no failure anywhere"
fi
has "$RUNALL" 'for src in tests/*_host_test.c; do' ||
    bad "B2. run_all.sh no longer globs tests/*_host_test.c — the host suite would never build this test"
clause "$c7" B2 "the host test links the real service, pins the indistinguishable-NOENT clause, and is built by run_all.sh"

# ── C1. THE CAP: a manifest that asks for the channel ────────────────────
# Everything above is the kernel half, and §9.1's own scope note used to say
# the tenant side was "the next increment". It is this one. A service no
# manifest can name registers nothing in a real boot, so the reachability
# chain continues in user/: the TENANT profile gains a fifth cap peered at
# exactly `kernel.env.catalog`, `n_caps` moves with it (a count that no
# longer counts the caps that exist is how a cap silently stops being
# granted), and the SYSTEM profile stays without one — only the tenant
# profile was to change, same reason as env_net_isolation's N2.
c8=$fail
# The caps live in the shared profile builder, not in the two thin wrappers
# that select it: `build_posix_manifest_tenant()` and
# `build_posix_manifest_tenant_gate()` differ only in the gate flag they pass,
# so reading either wrapper finds a six-line body and no caps at all. This is
# the same line main's §9.1 catalog change (#77) left behind — the builder was
# split and this extraction was not — which is why all three C1 checks below
# failed against a manifest that was in fact correct.
TENANT="$(fn_body "$MAN" 'fn build_posix_manifest_tenant_profile(')"
TENANTSHIM="$(fn_body "$MAN" 'pub fn build_posix_manifest_tenant(')"
SYSTEMMF="$(fn_body "$MAN" 'pub fn build_posix_manifest(')"
if [ -z "$TENANT" ] || [ -z "$TENANTSHIM" ] || [ -z "$SYSTEMMF" ]; then
    bad "C1. posix_manifest.rs: a profile builder is gone — the boundary cannot be evaluated"
fi
hasstr "$TENANTSHIM" 'build_posix_manifest_tenant_profile(' ||
    bad "C1. tenant manifest: build_posix_manifest_tenant() no longer delegates to the profile helper — the caps checked here would not be the ones it returns"
hasstr "$TENANT" 'peer: Some("kernel.env.catalog"),' ||
    bad "C1. tenant manifest: no cap peers at kernel.env.catalog — the service would register nobody in a real boot"
printf '%s\n' "$TENANT" | grep -A2 -F 'name: "catalog"' | grep -qF 'rights: 0x7' ||
    bad "C1. tenant manifest: the catalog cap's rights must be 0x7 (R|W|send), beside console, ramdisk and network"
hasstr "$TENANT" 'n_caps: 5,' ||
    bad "C1. tenant manifest: n_caps no longer counts all five tenant caps"
if hasstr "$SYSTEMMF" 'peer: Some("kernel.env.catalog"),'; then
    bad "C1. system profile: only the TENANT profile was to carry a catalog cap — the system profile must stay without one"
fi
has "$MAN" 'assert_eq!(cat_peer, "kernel.env.catalog",' ||
    bad "C1. posix_manifest.rs: the pin test no longer asserts the catalog peer — the positive half of the pin is gone"
clause "$c8" C1 "the tenant manifest names kernel.env.catalog with rights 0x7, n_caps counts it, the system profile does not carry it, and the pin test asserts it"

# ── C2. THE CLIENT: the four verbs, and the one status discipline ────────
# The wire's source of truth on this side, the client that speaks it, and
# every hop by which a shell command reaches it — the same chain shape W2
# pins for cap_create_sidecar(), continued into userland. The status anchor
# is not incidental: §9.1's contract is that the status word at CAT_STATUS
# is read on EVERY reply before anything else, and that the refusal's
# rendered text reaches the caller's transcript. A client that read the
# first body word instead would report a two-object list as PERM — the bug
# the kernel header records, re-created on the other side of the wire.
c9=$fail
has "$PROTO" 'pub const CAT_MAGIC: [u8; 8] = *b"AEROSCT\x01";' ||
    bad "C2. proto: the CAT_* magic is gone — the client has no wire to speak"
for verb in cat_info cat_list cat_stat cat_read; do
    has "$CATOPS" "fn $verb(&mut self" ||
        bad "C2. catalops.rs: the CatalogOps trait no longer declares $verb — §9.1's four verbs are the surface"
done
has "$CLIENT" 'impl<K: Kernel> CatalogOps for CatalogClient<K> {' ||
    bad "C2. catalog_client.rs: the client no longer implements CatalogOps — procmgr has nothing to dispatch through"
for call in CAT_INFO CAT_LIST CAT_STAT CAT_READ; do
    has "$CLIENT" "self.call($call," ||
        bad "C2. catalog_client.rs: no longer sends $call — a verb in the trait with no wire behind it"
done
has "$CLIENT" 'cat_status(reply)' ||
    bad "C2. catalog_client.rs: the status word is no longer read off the reply — §9.1's status discipline would be gone from the client"
has "$CLIENT" 'cat_text(reply)' ||
    bad "C2. catalog_client.rs: the service's rendered refusal is no longer surfaced — §9.1 requires it to reach the caller's transcript"
has "$BOOT" 'bib.find_cap(CAP_CHAN, "catalog")' ||
    bad "C2. boot.rs: the BIB's catalog cap is no longer resolved — a granted cap would never become a client"
has "$BOOT" 'CatalogClient::new(' ||
    bad "C2. boot.rs: the catalog client is never constructed"
has "$PM" 'pub fn set_catalog(' ||
    bad "C2. procmgr.rs: no way to install the client after boot"
has "$PM" 'pub fn catalog(&mut self)' ||
    bad "C2. procmgr.rs: ctx.catalog() is gone — applets cannot reach the surface"
has "$ENTRY" 'set_catalog(' ||
    bad "C2. entry.rs: the client is never installed into the ProcManager"
has "$APPLETS" 'pm.register_applet("catalog", catalog);' ||
    bad "C2. applets.rs: the `catalog` shell command is not registered — the surface has no user"
clause "$c9" C2 "the client speaks the four original verbs, reads the status word, surfaces the refusal text, and is wired manifest -> BIB -> boot -> procmgr -> applet"

# ── Q1. THE SQL PATH IS ON THE WIRE ──────────────────────────────────────
# §9.1's first cut refused a row-store table by name and named "the SQL
# path" as where it would be served. CAT_QUERY is that path, and it is only
# a path if BOTH halves carry it with the same numbers: a verb the kernel
# answers that the trait cannot send is unreachable, and a verb the client
# sends that the kernel has never heard of is CAT_ERR_UNKNOWN by definition.
# The applet subcommand is the last hop of the same chain C2 pins.
c10=$fail
has "$HDR" '#define CAT_VERB_QUERY 5u' ||
    bad "Q1. env_catalog.h: CAT_VERB_QUERY is gone — the SQL path has no verb on the kernel side"
has "$HDR" '#define CAT_ERR_QUERY 5u' ||
    bad "Q1. env_catalog.h: CAT_ERR_QUERY is gone — an engine refusal would have no status of its own"
has "$ENV" '{ 5, "CAT_QUERY" },' ||
    bad "Q1. env_catalog.c: the verb table no longer names CAT_QUERY — a refusal could not render it BY NAME"
has "$PROTO" 'pub const CAT_QUERY: u16 = 5;' ||
    bad "Q1. proto: CAT_QUERY is not declared, or is not 5 — the two halves would disagree"
has "$PROTO" 'pub const CAT_ERR_QUERY: u16 = 5;' ||
    bad "Q1. proto: CAT_ERR_QUERY is not declared, or is not 5 — the status would not be recognised"
has "$PROTO" 'pub fn encode_cat_query_body(' ||
    bad "Q1. proto: no encoder for the CAT_QUERY request body — a client would hand-roll the layout"
has "$PROTO" 'pub fn parse_cat_rows(' ||
    bad "Q1. proto: no decoder for a CAT_QUERY page — the wire's shape has no source of truth on this side"
has "$CATOPS" 'fn cat_query(&mut self' ||
    bad "Q1. catalops.rs: the trait no longer offers cat_query — procmgr's Box<dyn CatalogOps> cannot reach the SQL path"
has "$CLIENT" 'self.call(CAT_QUERY,' ||
    bad "Q1. catalog_client.rs: the client no longer sends CAT_QUERY — a trait method with no wire behind it"
has "$CLIENT" 'encode_cat_query_body(sql, page, limit, &mut body)' ||
    bad "Q1. catalog_client.rs: the client no longer builds the request body through the shared encoder"
has "$APPLETS" '"sql" => {' ||
    bad "Q1. applets.rs: the 'catalog sql' subcommand is gone — the SQL path has no user in a shell"
has "$APPLETS" 'cat.cat_query(sql.as_bytes(), page, limit)' ||
    bad "Q1. applets.rs: the sql arm no longer calls cat_query — a subcommand that asks nothing"
has "$APPLETS" 'sql [--page N] [--limit N] <SELECT statement>' ||
    bad "Q1. applets.rs: the usage line no longer documents the sql subcommand — an undiscoverable verb"
clause "$c10" Q1 "CAT_QUERY exists on both halves with matching numbers, has an encoder/decoder, and is reachable as 'catalog sql'"

# ── Q2. THE ORDER of CAT_QUERY's gates ───────────────────────────────────
# Every gate below is a property of POSITION, not of presence: a lookup
# that moved after execution would resolve a name the engine already read,
# a policy check after execution would be indistinguishable from an empty
# result, and a uid resolved from anywhere but proc_table would be an
# identity the wire supplied. Each is therefore asserted by line order
# INSIDE the QUERY arm (q_arm extracts it; the whole-file order would be
# satisfied by another verb's identical line).
c11=$fail
QARM="$(q_arm "$ENV")"
if [ -z "$QARM" ]; then
    bad "Q2. env_catalog.c: the CAT_VERB_QUERY arm is gone — there is no SQL path to evaluate"
else
    hasstr "$QARM" 'sql_parse((const char*)cat_sql, &cat_stmt, perr,' ||
        bad "Q2. env_catalog.c: the QUERY arm no longer parses the statement itself — a statement the kernel has not understood would reach the catalog"
    hasstr "$QARM" 'int idx = cat_find((const uint8_t*)s->table_name, tlen, e->partition);' ||
        bad "Q2. env_catalog.c: the FROM table is no longer resolved with cat_find() against the REGISTERED partition"
    hasstr "$QARM" 'cat_refuse(e, ty, tag, CAT_ERR_NOENT, 0)' ||
        bad "Q2. env_catalog.c: a foreign or absent table is no longer answered CAT_ERR_NOENT"
    hasstr "$QARM" 'proc_table[i].pid == e->pid' ||
        bad "Q2. env_catalog.c: the uid is no longer resolved from the channel's own pid"
    hasstr "$QARM" 'proc_table[i].partition_id == e->partition' ||
        bad "Q2. env_catalog.c: the descriptor's partition is no longer checked against the channel's — a stale registration could read"
    hasstr "$QARM" 'catalog_check_access(uid, s->table_name, PERM_READ)' ||
        bad "Q2. env_catalog.c: the SQL path's row-level policy check is no longer called — a denial would look like an empty result"
    hasstr "$QARM" 'cat_stmt.kind != SQL_STMT_SELECT' ||
        bad "Q2. env_catalog.c: the SELECT-only gate is gone — the mediated surface would admit a write statement"
    for shape in 'a JOIN is not served' 'a set operator is not served' \
                 'a CTE is not served' 'a subquery is not served'; do
        hasstr "$QARM" "$shape" ||
            bad "Q2. env_catalog.c: the QUERY arm no longer refuses $shape by name — a second table could be resolved outside the partition check"
    done
    # ORDER: parse -> lookup -> policy -> execute, each step by position.
    a="$(lines "$QARM" 'sql_parse((const char*)cat_sql, &cat_stmt, perr,')"
    b="$(lines "$QARM" 'int idx = cat_find((const uint8_t*)s->table_name, tlen, e->partition);')"
    if [ -z "$a" ] || [ -z "$b" ] || [ "$a" -ge "$b" ]; then
        bad "Q2. env_catalog.c: the statement must PARSE before any table name is resolved — a lookup on unparsed text is how a name gets read outside the boundary"
    fi
    a="$b"
    b="$(lines "$QARM" 'catalog_check_access(uid, s->table_name, PERM_READ)')"
    if [ -z "$a" ] || [ -z "$b" ] || [ "$a" -ge "$b" ]; then
        bad "Q2. env_catalog.c: the boundary lookup must come BEFORE the policy check — policy on a table the caller may not name would be the wrong question"
    fi
    a="$b"
    b="$(lines "$QARM" 'sql_execute(uid, (const char*)cat_sql, &cat_result)')"
    if [ -z "$a" ] || [ -z "$b" ] || [ "$a" -ge "$b" ]; then
        bad "Q2. env_catalog.c: catalog_check_access() must run BEFORE sql_execute() — a denial after execution is an empty result, not an answer"
    fi
    a="$(lines "$QARM" 'proc_table[i].pid == e->pid')"
    if [ -z "$a" ] || [ -z "$b" ] || [ "$a" -ge "$b" ]; then
        bad "Q2. env_catalog.c: the uid must be resolved from proc_table BEFORE sql_execute() — the engine would otherwise run as an identity the wire supplied"
    fi
fi
clause "$c11" Q2 "CAT_QUERY's gates run in order: parse, resolve inside the registered partition, uid off proc_table, policy, then execute"

# ── Q3. ONE execution site, SIX verbs, the cursor's own length ───────────
# §9.1's first cut was read-only, and the install note's G1 added exactly
# ONE write verb on top of it. These teeth keep that arithmetic honest: a
# second sql_execute() would be a path the gate above never admitted, a
# seventh verb would be a surface no increment answered for, and the send
# length must stay g.off (the offset the cursor advanced to), not the
# pre-fetch `off` — a head that reports rows the bytes do not carry is a
# parse failure waiting to be blamed on the client.
c12=$fail
NSQL="$(grep -cF 'sql_execute(uid,' "$ENV" 2>/dev/null)"
if [ "$NSQL" != "1" ]; then
    bad "Q3. env_catalog.c: expected exactly ONE sql_execute() call site, found $NSQL — a second would be a path that runs a statement the gate above never admitted"
fi
NVERBS="$(grep -cE '\{ [0-9], "CAT_[A-Z_]+" \},' "$ENV" 2>/dev/null)"
if [ "$NVERBS" != "6" ]; then
    bad "Q3. env_catalog.c: expected exactly SIX verbs in the table (five reads plus CAT_APP_INSTALL), found $NVERBS — a seventh would be a verb §9.1 and the install note did not answer for"
fi
has "$ENV" 'cat_refuse(e, ty, tag, CAT_ERR_UNKNOWN, 0)' ||
    bad "Q3. env_catalog.c: the unknown-verb refusal is gone — a verb outside the table would be answered something else"
has "$ENV" 'cat_send(e, cat_reply, g.off, tag);' ||
    bad "Q3. env_catalog.c: the CAT_QUERY reply is not sent at g.off — sending the pre-fetch offset hands back a head that promises rows the bytes do not carry"
clause "$c12" Q3 "one execution site, six verbs, unknown still refused, and the reply sent at the cursor's own length"

# ── Q4. THE INSTALL VERB IS THE ONE THE NOTE OWNS ────────────────────────
# The install note's first increment is a brokered write verb that stamps
# partition_id from the PROCESS DESCRIPTOR, never from the request, and that
# cannot be widened into another type. Each of those is a property of source
# POSITION or of an exact line, so each is pinned here rather than assumed:
# an identity check moved below the create would be a check after the write,
# and a stamp that read a wire field would look identical everywhere else.
i_arm() {
    awk 'index($0, "case CAT_VERB_APP_INSTALL:") { grab = 1 }
         grab && /^    default:/ { exit }
         grab { print }' "$1"
}
c13=$fail
IARM="$(i_arm "$ENV")"
if [ -z "$IARM" ]; then
    bad "Q4. env_catalog.c: the CAT_VERB_APP_INSTALL arm is gone — the note's one write verb has no code"
else
    has "$HDR" '#define CAT_VERB_APP_INSTALL 6u' ||
        bad "Q4. env_catalog.h: CAT_VERB_APP_INSTALL is not defined as 6 — the verb the host test and a client would send has no number"
    has "$ENV" '{ 6, "CAT_APP_INSTALL" },' ||
        bad "Q4. env_catalog.c: the verb table no longer names CAT_APP_INSTALL — a refusal could not render it BY NAME"
    hasstr "$IARM" 'proc_table[i].pid == e->pid' ||
        bad "Q4. env_catalog.c: the install no longer resolves the caller from the channel's pid — the descriptor's identity is the only identity it has"
    hasstr "$IARM" 'if (caller->partition_id != e->partition) {' ||
        bad "Q4. env_catalog.c: the descriptor's partition is no longer checked against the channel's — a stale registration could write into the new partition"
    hasstr "$IARM" 'if (want_type != (uint8_t)OBJ_TYPE_PROGRAM) {' ||
        bad "Q4. env_catalog.c: the TYPE gate is gone — a caller could mint a DB_TABLE or a SYSTEM_METADATA row through the install path"
    hasstr "$IARM" 'o->partition_id  = e->partition;' ||
        bad "Q4. env_catalog.c: the partition stamp is gone or no longer reads the channel's partition — the note's rule is stamp from the descriptor, never the request"
    hasstr "$IARM" 'cat_refuse(e, ty, tag, CAT_ERR_FULL,' ||
        bad "Q4. env_catalog.c: the catalog-full refusal is gone — G7's ceiling would become a silent no-op"
    # ORDER: identity, then type, then the stamp. Each is a position check
    # because all three still compile when reordered.
    a="$(lines "$IARM" 'for (int i = 0; i < PROC_MAX; i++) {')"
    b="$(lines "$IARM" 'if (want_type != (uint8_t)OBJ_TYPE_PROGRAM) {')"
    c="$(lines "$IARM" 'o->partition_id  = e->partition;')"
    if [ -z "$a" ] || [ -z "$b" ] || [ -z "$c" ] || [ "$a" -ge "$b" ] || [ "$b" -ge "$c" ]; then
        bad "Q4. env_catalog.c: the install must check the identity, then the type, before it stamps and creates — a gate after the write is not a gate"
    fi
fi
NSTAMP="$(grep -cF 'o->partition_id  = e->partition;' "$ENV" 2>/dev/null)"
if [ "$NSTAMP" != "1" ]; then
    bad "Q4. env_catalog.c: expected exactly ONE partition stamp from the channel, found $NSTAMP — a second would be a write path whose partition comes from somewhere else"
fi
clause "$c13" Q4 "CAT_APP_INSTALL stamps the channel's partition after the identity and type gates, and refuses a full catalog by name"

# ── Q5. THE TENANT INSTALL ARM ───────────────────────────────────────────
# Q4 pins the kernel's half of verb 6. This is the half a shell line has to
# cross: the number on BOTH sides, the encoder that lays out the body, the
# trait method the applet dispatches through, the client's send, and the
# `install` arm with its own shape checks. The live guard
# (tests/env_catalog_live_check.sh, section 8) now drives install too, but it
# needs a running cluster; this clause is the half that runs on a build, and
# the one that notices the arm going away before anything is booted.
#
# The two ORDER teeth are the ones that matter most: a client that sent
# first and checked the shape afterwards would still refuse the bad name,
# with a CAT_ERR_SHAPE the service answered instead of a local one, and an
# applet that asked before it parsed its pages would hand the channel a
# page count it never validated.
app_arm() {
    awk 'index($0, "\"install\" => {") { grab = 1 }
         grab && /^        other => \(/ { exit }
         grab { print }' "$1"
}
client_install() {
    awk '/^    pub fn app_install\(&mut self, name: &\[u8\], size_pages: u16\)/ { grab = 1 }
         grab && /^    }/ { print; exit }
         grab { print }' "$1"
}
c14=$fail
has "$PROTO" 'pub const CAT_APP_INSTALL: u16 = 6;' ||
    bad "Q5. proto: CAT_APP_INSTALL is not declared as 6 — the tenant could not send the verb Q4 answers"
has "$PROTO" 'pub const CAT_OBJ_TYPE_PROGRAM: u8 = 7;' ||
    bad "Q5. proto: CAT_OBJ_TYPE_PROGRAM is gone, or is not 7 — an install would name a type the kernel does not make"
has "$PROTO" 'pub const CAT_APP_REPLY: usize = 20;' ||
    bad "Q5. proto: CAT_APP_REPLY is gone, or is not 20 bytes — the reply the kernel stamps has no shape on this side"
has "$PROTO" 'pub fn encode_cat_app_install_body(' ||
    bad "Q5. proto: no encoder for the CAT_APP_INSTALL request body — a client would hand-roll the layout"
has "$CATOPS" 'fn cat_app_install(' ||
    bad "Q5. catalops.rs: the trait no longer offers cat_app_install — procmgr's Box<dyn CatalogOps> cannot reach the write verb"
CBODY="$(client_install "$CLIENT")"
if [ -z "$CBODY" ]; then
    bad "Q5. catalog_client.rs: CatalogClient::app_install() is gone — the trait method has no wire behind it"
else
    hasstr "$CBODY" 'encode_cat_app_install_body(' ||
        bad "Q5. catalog_client.rs: the client no longer builds the request body through the shared encoder"
    hasstr "$CBODY" 'CAT_OBJ_TYPE_PROGRAM,' ||
        bad "Q5. catalog_client.rs: the client no longer names the PROGRAM type — the kernel's type gate would refuse every install, or admit one the caller asked for"
    hasstr "$CBODY" 'CAT_ERR_SHAPE,' ||
        bad "Q5. catalog_client.rs: the local shape refusal is gone — a bad name would go to the kernel to be refused, and the caller would read a service line the service never composed"
    hasstr "$CBODY" 'self.call(CAT_APP_INSTALL,' ||
        bad "Q5. catalog_client.rs: the client no longer sends CAT_APP_INSTALL — a verb on the wire with no sender"
    a="$(lines "$CBODY" 'CAT_ERR_SHAPE,')"
    b="$(lines "$CBODY" 'self.call(CAT_APP_INSTALL,')"
    if [ -z "$a" ] || [ -z "$b" ] || [ "$a" -ge "$b" ]; then
        bad "Q5. catalog_client.rs: the shape must be refused BEFORE the round trip — a check after the send is an answer from the service, not a local refusal"
    fi
fi
AARM="$(app_arm "$APPLETS")"
if [ -z "$AARM" ]; then
    bad "Q5. applets.rs: the 'catalog install' arm is gone — the write verb has no user in a shell"
else
    hasstr "$AARM" 'cat.cat_app_install(name, CAT_OBJ_TYPE_PROGRAM, pages)' ||
        bad "Q5. applets.rs: the install arm no longer calls cat_app_install with the PROGRAM type — a subcommand that asks nothing"
    hasstr "$AARM" 'if pages == 0 {' ||
        bad "Q5. applets.rs: the install arm no longer refuses zero pages locally"
    hasstr "$AARM" 'name.len() >= CAT_MAX_NAME' ||
        bad "Q5. applets.rs: the install arm no longer refuses a name the kernel's own field cannot carry"
    a="$(lines "$AARM" 'if pages == 0 {')"
    b="$(lines "$AARM" 'cat.cat_app_install(name, CAT_OBJ_TYPE_PROGRAM, pages)')"
    if [ -z "$a" ] || [ -z "$b" ] || [ "$a" -ge "$b" ]; then
        bad "Q5. applets.rs: the page count must be checked BEFORE the channel is asked — a usage error answered by the service is a refusal the tenant caused"
    fi
fi
# The usage STRING, not the doc comment above the function: an anchor any
# prose can satisfy is not a tooth (N12). catalog_usage() is what a tenant
# types `catalog help` to read.
USAGE="$(fn_body "$APPLETS" 'fn catalog_usage() -> &')"
if ! hasstr "$USAGE" 'install NAME PAGES'; then
    bad "Q5. applets.rs: catalog_usage() no longer documents 'install NAME PAGES' — an undiscoverable write verb"
fi
clause "$c14" Q5 "the tenant half of verb 6: the number, the encoder, the trait method, the client's send after its own shape check, and the applet's validated install arm"

echo ""
if [ "$fail" -eq 0 ]; then
    echo "env_catalog_broker_check: all clauses held"
else
    echo "env_catalog_broker_check: FAILED"
fi
exit $([ "$fail" -eq 0 ] && echo 0 || echo 1)
