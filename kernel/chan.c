/*
 * chan.c — AeroSLS Phase 5 channel transport (the sidecar-facing kabi
 * contract: docs/AeroSLS-Sidecar-Channels-Transport-Spec-v0.1.md §3-§5).
 *
 * This file implements the kernel side of the extern "C" declarations in
 * user/proto/src/kabi.rs — k_chan_wait / k_chan_recv / k_chan_send /
 * k_chan_close / k_cap_info — over the Phase-3 message transport
 * (cap_send_msg / cap_recv_msg in cap.c). The sidecar-side shims (same
 * names, in kabi.rs behind the `target` feature) forward to these via
 * syscalls 311-315, whose request structs mirror the kabi signatures.
 *
 * Contract deltas vs. the Phase-3 syscalls (302/303):
 *   - Returns the transport's POSITIVE CAP_ERR_* codes (0 = CAP_ERR_OK),
 *     NOT the negative CAP_E* codes of the Phase-3 syscalls.
 *   - k_chan_recv reports the head's KIND (CH_KIND_MSG | CH_KIND_CLOSE)
 *     and honors the no-loss rule: an undersized recv (buf or slots)
 *     returns CAP_ERR_BUFSZ with `needed` and does NOT consume the
 *     message (transport spec §3.4).
 *   - k_chan_wait polls a LIST of endpoints and returns the index + kind
 *     of the first ready one.
 *   - k_chan_close is idempotent and delivers a CLOSE event to the peer
 *     after its message queue drains (close_evt[] state on the channel;
 *     cap.c's queue format is untouched).
 *   - k_cap_info introspects one of the caller's own caps.
 *
 * Honest limits (each documented where it bites):
 *   - BLOCKING WAIT, BLOCKING SEND, AND DEADLINES ARE REAL. k_chan_wait
 *     with CH_TIMEOUT_NONE and a queue-full k_chan_send with timeout_ns ==
 *     0 park the caller on the listed channels (cap_wait_chans, process.c
 *     — the same park/resume machinery as the Phase-1.5 blocking recv,
 *     generalized to a channel LIST via park_syscall); a later enqueue /
 *     a slot freed by recv / an explicit close / peer-death wakes them to
 *     re-run the syscall. A FINITE timeout parks WITH a deadline: the
 *     timer ISR (cap_park_deadline_tick, one call per ~10 ms tick) wakes
 *     the park when the deadline passes and the re-run then returns
 *     CAP_ERR_TIMEOUT. Deadline granularity is one tick (KERNEL_TICK_NS,
 *     ~10 ms, calibration-dependent): a sub-tick timeout is rounded UP, so
 *     a 1 ns deadline is met within one tick period, not instantaneously
 *     — the SDK-side retry loop still supplies finer user-visible
 *     timeouts where it needs them.
 *   - NEW_CHANNEL events (path-4 k_chan_create) are not produced; the
 *     kind constant exists so wait/recv can report it once the dynamic
 *     creation path lands.
 *   - The request/reply window (spec §3.3) is not enforced: F_REPLY is
 *     accepted and ignored (the transport has no outstanding_tag
 *     bookkeeping). NO_REPLY + any cap argument IS rejected (CAP_ERR_PROTO)
 *     — the transport's moved MEM caps are transient by nature, and
 *     transient grants require a reply window (§3.4).
 */
#include "cap.h"
#include "process.h"   /* E7 increment 12: the reply payload's staged
                        * destination lives on the descriptor (the
                        * copy-in aims where the FIRST trap said) */
#include "linux_thread.h"  /* E7 TG-1 I1: the getdents64 cursor is group-owned */
#include "linux_abi.h"   /* E7 increment 3: SYS_LINUX_TRAP_RESUME, the request
                          * struct, linux_syscall_apply_reply, errno map;
                          * increment 29b: linux_sig_return_reply_ok, the
                          * return trip's gate */
#include "kernel_io.h"
#include "timer.h"   /* Phase 5 deadlines: kernel_tick_counter, KERNEL_TICK_NS */
#include <stddef.h>

/* ─── Slot → channel resolution ───────────────────────────────────────────── */
/* Table index for pid, mirroring cap.c's cap_table_index lookup via .pid
 * (cap_table_index itself is static in cap.c). -1 = no table.
 *
 * E7 TG-1 I4: resolve a GROUP MEMBER to its leader first, exactly as
 * cap_table_index does. A cloned sibling's own pid has no bound table, so
 * the bare search returned -1 and callers fell back to the kernel table —
 * where slots 0/1 are console channels. The live openat probe caught it:
 * the child's openat posted to chan 5 (console) instead of the group's
 * probe channel, so its park was on a channel the sidecar's reply could
 * never wake. The group's slots are the same numbers (0/1); only the table
 * they name was wrong. */
static int chan_table_for_pid(uint32_t pid) {
    pid = proc_group_cap_owner(pid);
    for (int i = 0; i < CAP_TABLE_MAX; i++)
        if (cap_tables[i].pid == pid) return i;
    return -1;
}

static int chan_word_valid(uint64_t w) {
    uint32_t ty = (uint32_t)((w >> CAP_TYPE_SHIFT) & CAP_TYPE_MASK);
    uint32_t st = (uint32_t)((w >> CAP_STATE_SHIFT) & CAP_STATE_MASK);
    return ty != CAP_TYPE_NONE && st == CAP_STATE_VALID && !(w & CAP_RSVD_MASK);
}

/* Resolve the caller's `slot` to a live channel endpoint. `want_type` is
 * CAP_TYPE_CHAN_R, CAP_TYPE_CHAN_W, or 0 (either — used by close). Fills
 * *out_chan_id (index into cap_channels[]) and *out_dir (0 = end0, 1 =
 * end1). Returns CAP_ERR_OK or a CAP_ERR_* code. */
static int chan_resolve(uint32_t pid, uint16_t slot, uint32_t want_type,
                        uint32_t* out_chan_id, int* out_dir) {
    int ti = chan_table_for_pid(pid);
    if (ti < 0) return CAP_ERR_NOTFOUND;
    if (slot >= CAP_TABLE_ENTRIES) return CAP_ERR_RANGE;
    uint64_t w = cap_tables[ti].slots[slot].word;
    if (!chan_word_valid(w)) return CAP_ERR_REVOKED;
    uint32_t ty = (uint32_t)((w >> CAP_TYPE_SHIFT) & CAP_TYPE_MASK);
    if (ty != CAP_TYPE_CHAN_R && ty != CAP_TYPE_CHAN_W) return CAP_ERR_TYPE;
    if (want_type != 0 && ty != want_type) return CAP_ERR_TYPE;
    if (want_type == CAP_TYPE_CHAN_R &&
        !((w >> CAP_PERM_SHIFT) & CAP_PERM_RECV)) return CAP_ERR_RIGHTS;
    if (want_type == CAP_TYPE_CHAN_W &&
        !((w >> CAP_PERM_SHIFT) & CAP_PERM_SEND)) return CAP_ERR_RIGHTS;
    uint32_t obj_id = (uint32_t)((w >> CAP_OBJ_SHIFT) & CAP_OBJ_MASK);
    if (obj_id >= CAP_OBJECT_MAX) return CAP_ERR_REVOKED;
    struct CapObject* o = &cap_objects[obj_id];
    if (!o->active || o->kind != CAP_OBJ_KIND_CHAN) return CAP_ERR_REVOKED;
    uint32_t chan_id = o->chan_id;
    if (chan_id >= CAP_CHAN_MAX) return CAP_ERR_REVOKED;
    struct CapChannel* ch = &cap_channels[chan_id];
    if (!ch->active) return CAP_ERR_STATE;
    *out_chan_id = chan_id;
    *out_dir = (pid == ch->end0_pid) ? 0 : 1;
    return CAP_ERR_OK;
}

/* Map a Phase-3 negative CAP_E* code to the transport's CAP_ERR_*. */
static int chan_map_err(int cap_e) {
    switch (cap_e) {
        case 0:                return CAP_ERR_OK;
        case CAP_EBADF:        return CAP_ERR_NOTFOUND;
        case CAP_ECAPREVOKED:  return CAP_ERR_REVOKED;
        case CAP_EINVAL:       return CAP_ERR_TYPE;    /* not a CHAN_W / bad desc */
        case CAP_EAGAIN:       return CAP_ERR_TIMEOUT; /* queue full / empty */
        case CAP_ENOMEM:       return CAP_ERR_NOMEM;
        case CAP_ENOSPC:       return CAP_ERR_NOMEM;   /* payload pool exhausted */
        case CAP_ERANGE:       return CAP_ERR_RANGE;
        case CAP_ETABLEFULL:   return CAP_ERR_SPACE;
        default:               return CAP_ERR_PROTO;
    }
}

/* Convert a RELATIVE deadline (nanoseconds) to an ABSOLUTE deadline in
 * kernel ticks, rounded UP to whole ~10 ms ticks (KERNEL_TICK_NS) and
 * saturating at UINT64_MAX (a huge-but-finite timeout becomes a deadline
 * ~5.8e9 years out — effectively never, but never a wrapped small value;
 * the wrapping case is a real hazard for the SDK's TIMEOUT_NONE = u64::MAX
 * constant, see below). CH_TIMEOUT_NONE is handled by the CALLERS before
 * this (it means block-forever, deadline 0), because adding KERNEL_TICK_NS
 * to u64::MAX would wrap to ~0 ticks and make a "block forever" send
 * expire instantly. */
static uint64_t chan_deadline_from_ns(uint64_t timeout_ns) {
    uint64_t add = KERNEL_TICK_NS - 1;
    uint64_t ticks;
    if (timeout_ns > UINT64_MAX - add)
        ticks = UINT64_MAX / KERNEL_TICK_NS;   /* saturate */
    else
        ticks = (timeout_ns + add) / KERNEL_TICK_NS;
    uint64_t now = kernel_tick_counter;
    if (now > UINT64_MAX - ticks) return UINT64_MAX;
    return now + ticks;
}

/* ─── k_chan_wait ────────────────────────────────────────────────────────────
 * Poll `chans` (caller's CHAN_R slots) in order; return the index and the
 * head entry's kind of the first ready endpoint. Nothing ready → BLOCK:
 * park the caller on the resolved channels (cap_wait_chans) and re-run the
 * wait on wake. CH_TIMEOUT_NONE blocks forever; a finite timeout parks
 * WITH a deadline — the timer ISR wakes the park when the deadline passes
 * and this re-run then returns CAP_ERR_TIMEOUT. `req` is the
 * SLSChanWaitRequest the park's resume re-runs. */
int k_chan_wait(uint32_t pid, const uint16_t* chans, uint32_t n,
                uint64_t timeout_ns, uint32_t* out_idx, uint16_t* out_kind,
                void* req) {
    if (!chans || n == 0 || n > CHAN_WAIT_MAX_CHANS) return CAP_ERR_PROTO;
    if (!out_idx || !out_kind) return CAP_ERR_PROTO;
    *out_idx = 0;
    *out_kind = CH_KIND_NONE;

    /* Deadline bookkeeping. A RE-RUN (woken by an event or the deadline
     * tick) takes the ORIGINAL absolute deadline from the parked state
     * (cap_park_deadline_take), so re-parks after spurious wakes never
     * extend a finite timeout. A fresh call (nothing stored) computes
     * now + timeout_ns, rounded UP to whole ~10 ms ticks. 0 = block
     * forever (CH_TIMEOUT_NONE). */
    uint64_t deadline = cap_park_deadline_take();
    if (deadline == 0 && timeout_ns != CH_TIMEOUT_NONE)
        deadline = chan_deadline_from_ns(timeout_ns);

    uint32_t chan_ids[CHAN_WAIT_MAX_CHANS];
    int dirs[CHAN_WAIT_MAX_CHANS];
    for (uint32_t i = 0; i < n; i++) {
        uint32_t chan_id;
        int dir;
        int r = chan_resolve(pid, chans[i], CAP_TYPE_CHAN_R, &chan_id, &dir);
        if (r != CAP_ERR_OK) return r;   /* every listed handle must be valid */
        chan_ids[i] = chan_id;
        dirs[i] = dir;
        struct CapChannel* ch = &cap_channels[chan_id];
        cap_lock(&ch->lock);
        int ready = (ch->qdepth[dir] > 0);
        uint16_t kind = CH_KIND_MSG;
        if (!ready && ch->close_evt[dir]) { ready = 1; kind = CH_KIND_CLOSE; }
        cap_unlock(&ch->lock);
        if (ready) {
            *out_idx = i;
            *out_kind = kind;
            return CAP_ERR_OK;
        }
    }
    /* Nothing ready. Park the caller on the resolved channel ids
     * (cap_wait_chans — process.c's strong override): a later enqueue
     * (cap_send_msg's wake), explicit close, peer-death (teardown's
     * wake), or the deadline tick (cap_park_deadline_tick) resumes the
     * process, which re-runs THIS syscall and re-polls the same request —
     * the wake cannot be lost and the wait returns the data/event that
     * woke it (or CAP_ERR_TIMEOUT when the deadline elapsed with nothing
     * ready). A deadline that has already passed returns CAP_ERR_TIMEOUT
     * without re-parking. Single-CPU atomicity makes check-then-park
     * safe: this syscall does not yield until the park's switch, so
     * nothing can enqueue between the last poll and the waiting-set
     * registration. The weak default (host tests) returns 0 →
     * CAP_ERR_TIMEOUT, preserving scan-once semantics. */
    if (deadline != 0 && kernel_tick_counter >= deadline) {
        /* SMP hardening (the e1000 first-nettest tail flake): with sidecars
         * on multiple cores, a sender can enqueue between our poll above
         * and this deadline check — its cap_wake_chan then finds nobody
         * BLOCKED (we are RUNNING mid-syscall) and the wake is lost; the
         * pre-check would return TIMEOUT stranding an already-sent
         * message (observed live: NETBOOT FAILED 0xA with the tag=1 reply
         * still queued in the NET channel). One final locked poll here:
         * the sender's queue unlock happens-before this lock acquisition,
         * so any enqueue that completed before we decided is seen. */
        for (uint32_t i = 0; i < n; i++) {
            struct CapChannel* ch = &cap_channels[chan_ids[i]];
            int d = dirs[i];
            cap_lock(&ch->lock);
            int ready = (ch->qdepth[d] > 0);
            uint16_t kind = CH_KIND_MSG;
            if (!ready && ch->close_evt[d]) { ready = 1; kind = CH_KIND_CLOSE; }
            cap_unlock(&ch->lock);
            if (ready) {
                *out_idx = i;
                *out_kind = kind;
                return CAP_ERR_OK;
            }
        }
        return CAP_ERR_TIMEOUT;   /* deadline elapsed; nothing arrived */
    }
    for (;;) {
        int parked = cap_wait_chans(chan_ids, n, req, SYS_SLS_CHAN_WAIT, deadline);
        /* Two ways back: (a) could not park (host-test weak default, or
         * kernel context with no process) — honor the old scan-once
         * semantics and return TIMEOUT; (b) the park's 1-tick hlt was
         * interrupted without a handoff (the timer ISR's
         * cap_park_deadline_tick marks us resumable but interrupt.asm
         * irets straight back here — nobody switched to us). In case (b)
         * we MUST re-park in-kernel until the caller's real deadline:
         * returning TIMEOUT here strands every wait whose message
         * cadence exceeds one tick (the deferred IRQ drain refills the
         * timer channel every ~10 ticks, so a userspace retry loop with
         * 5 one-tick attempts starved mid-window and the irqtest probe
         * exited with MCR loopback still on — console TX stayed
         * suppressed and the boot wedged in a silent blackout). The
         * deadline is re-checked (with the SMP final poll) at the top of
         * the loop, so a finite timeout still returns CAP_ERR_TIMEOUT at
         * the right moment and a real wake still resumes us with the
         * message in hand. */
        if (!parked)
            return CAP_ERR_TIMEOUT;   /* could not park (host/kernel ctx) */

        for (uint32_t i = 0; i < n; i++) {
            struct CapChannel* ch = &cap_channels[chan_ids[i]];
            int d = dirs[i];
            cap_lock(&ch->lock);
            int ready = (ch->qdepth[d] > 0);
            uint16_t kind = CH_KIND_MSG;
            if (!ready && ch->close_evt[d]) { ready = 1; kind = CH_KIND_CLOSE; }
            cap_unlock(&ch->lock);
            if (ready) {
                *out_idx = i;
                *out_kind = kind;
                return CAP_ERR_OK;
            }
        }
        if (deadline != 0 && kernel_tick_counter >= deadline) {
            for (uint32_t i = 0; i < n; i++) {
                struct CapChannel* ch = &cap_channels[chan_ids[i]];
                int d = dirs[i];
                cap_lock(&ch->lock);
                int ready = (ch->qdepth[d] > 0);
                uint16_t kind = CH_KIND_MSG;
                if (!ready && ch->close_evt[d]) { ready = 1; kind = CH_KIND_CLOSE; }
                cap_unlock(&ch->lock);
                if (ready) {
                    *out_idx = i;
                    *out_kind = kind;
                    return CAP_ERR_OK;
                }
            }
            return CAP_ERR_TIMEOUT;
        }
        /* deadline not elapsed: loop and re-park */
    }
}

/* ─── k_chan_recv ────────────────────────────────────────────────────────────
 * Receive one message/event from `chan` (caller's CHAN_R slot). Delivers a
 * queued CLOSE event once the message queue is drained; otherwise the head
 * MSG. Undersize (buf_len < payload or n_slots < cap count) → CAP_ERR_BUFSZ
 * with `needed` = (caps_needed << 16) | payload_needed, message NOT
 * consumed. Empty queue → CAP_ERR_STATE (the fake kernel's convention). */
int k_chan_recv(uint32_t pid, uint16_t chan, void* buf, uint32_t buf_len,
                struct SLSChanCapRef* slots, uint32_t n_slots,
                struct SLSChanRecvOut* out) {
    if (!out) return CAP_ERR_PROTO;
    out->kind = CH_KIND_NONE;
    out->flags = 0;
    out->tag = 0;
    out->len = 0;
    out->n_caps = 0;
    out->needed = 0;

    uint32_t chan_id;
    int dir;
    int r = chan_resolve(pid, chan, CAP_TYPE_CHAN_R, &chan_id, &dir);
    if (r != CAP_ERR_OK) return r;
    struct CapChannel* ch = &cap_channels[chan_id];

    cap_lock(&ch->lock);
    if (ch->qdepth[dir] == 0) {
        /* Empty: deliver a pending CLOSE event (after all in-flight
         * messages), else report the empty state. */
        if (ch->close_evt[dir]) {
            uint16_t reason = ch->close_reason[dir];
            uint32_t detail = ch->close_detail[dir];
            if (buf_len < 8) {
                out->needed = 8;              /* close body: reason u16 + detail u32 + pad */
                cap_unlock(&ch->lock);
                return CAP_ERR_BUFSZ;         /* not consumed */
            }
            ch->close_evt[dir] = 0;           /* delivered exactly once */
            cap_unlock(&ch->lock);
            uint8_t* p = (uint8_t*)buf;
            p[0] = (uint8_t)(reason & 0xFF);
            p[1] = (uint8_t)(reason >> 8);
            p[2] = (uint8_t)(detail & 0xFF);
            p[3] = (uint8_t)((detail >> 8) & 0xFF);
            p[4] = (uint8_t)((detail >> 16) & 0xFF);
            p[5] = (uint8_t)((detail >> 24) & 0xFF);
            p[6] = 0;
            p[7] = 0;
            out->kind = CH_KIND_CLOSE;
            out->flags = 0;
            out->tag = 0;
            out->len = 8;
            out->n_caps = 0;
            return CAP_ERR_OK;
        }
        cap_unlock(&ch->lock);
        return CAP_ERR_STATE;
    }
    /* Peek the head for the no-loss size check. The queue can only grow
     * between here and cap_recv_msg (send appends), so the head is stable. */
    uint32_t entry = ch->qhead[dir] % CHAN_QUEUE_DEPTH;
    struct ChanMsg* m = &ch->q[dir][entry];
    uint32_t need = m->payload_len;
    uint32_t needc = m->n_caps;
    cap_unlock(&ch->lock);

    if (buf_len < need || n_slots < needc) {
        out->needed = ((needc & 0xFFFFu) << 16) | (need & 0xFFFFu);
        return CAP_ERR_BUFSZ;   /* message stays queued */
    }

    uint32_t plen = 0, tag = 0, tflags = 0;
    uint16_t n_inst = 0;
    struct SLSCapDesc descs[CAP_MSG_MAX_CAPS];
    int rr = cap_recv_msg(pid, chan, buf, buf_len, &plen,
                          (uint16_t)n_slots, descs, &n_inst, &tag, &tflags);
    if (rr < 0) return chan_map_err(rr);

    out->kind = CH_KIND_MSG;
    out->flags = (tflags & 0x1u) ? CH_F_NO_REPLY : 0;   /* transport bit0 → kabi bit1 */
    out->tag = tag;
    out->len = plen;
    out->n_caps = n_inst;
    if (slots) {
        for (uint16_t i = 0; i < n_inst && i < n_slots; i++) {
            uint32_t oid = cap_debug_objid(pid, descs[i].slot);
            uint64_t pbase = (oid != 0xFFFFFFFFu) ? cap_debug_obj_phys(oid) : 0;
            slots[i].handle = descs[i].slot;   /* the receiver's NEW slot */
            slots[i].rights = descs[i].rights;
            slots[i].flags  = descs[i].flags;
            slots[i].pad    = 0;
            slots[i].base   = pbase + descs[i].offset;   /* sender base + offset */
            slots[i].len    = descs[i].len;
        }
    }
    return CAP_ERR_OK;
}

/* ─── k_chan_send ────────────────────────────────────────────────────────────
 * Send one MSG on `chan` (caller's CHAN_W slot). NO_REPLY + cap arguments
 * is rejected atomically (CAP_ERR_PROTO — moved caps are transient and
 * need a reply window). Queue full → BLOCK: park the sender on the
 * channel (cap_wait_chans, park_syscall = SYS_SLS_CHAN_SEND); a recv
 * freeing a slot (cap_recv_msg's wake) resumes it to re-run THIS send,
 * which now enqueues. timeout_ns == 0 blocks forever; a finite timeout
 * parks WITH a deadline — the timer ISR wakes the park when the deadline
 * passes and the re-run then returns CAP_ERR_TIMEOUT. A park that could
 * not happen (kernel context / nothing runnable) → CAP_ERR_TIMEOUT,
 * nothing enqueued. `req` is the SLSChanSendRequest the park's resume
 * re-runs. */
int k_chan_send(uint32_t pid, uint16_t chan, uint32_t tag, uint16_t flags,
                const void* payload, uint32_t payload_len,
                const struct SLSCapDesc* caps, uint16_t n_caps,
                uint64_t timeout_ns, void* req) {
    if (payload_len > CAP_MSG_MAX_PAYLOAD) return CAP_ERR_RANGE;
    if (n_caps > CAP_MSG_MAX_CAPS) return CAP_ERR_RANGE;
    if (payload_len > 0 && !payload) return CAP_ERR_PROTO;
    if (n_caps > 0 && !caps) return CAP_ERR_PROTO;
    if ((flags & CH_F_NO_REPLY) && n_caps > 0) return CAP_ERR_PROTO;

    /* Deadline bookkeeping (same shape as k_chan_wait): timeout_ns == 0
     * OR CH_TIMEOUT_NONE blocks until enqueued (deadline 0 = forever — the
     * SDK passes TIMEOUT_NONE for every blocking send, so u64::MAX must
     * mean forever here, never a wrapped deadline); any other finite
     * timeout blocks with a deadline. A re-run takes the ORIGINAL absolute
     * deadline (never extended); a fresh call computes now + timeout_ns,
     * rounded UP to whole ~10 ms ticks. */
    uint64_t deadline = cap_park_deadline_take();
    if (deadline == 0 && timeout_ns != 0 && timeout_ns != CH_TIMEOUT_NONE)
        deadline = chan_deadline_from_ns(timeout_ns);

    uint32_t chan_id;
    int dir;
    /* Accept both CHAN_W (normal send) and CHAN_R (reply from server on
     * its receive handle — the kernel routes to the peer's receive queue). */
    int r = chan_resolve(pid, chan, CAP_TYPE_CHAN_W, &chan_id, &dir);
    if (r == CAP_ERR_TYPE)
        r = chan_resolve(pid, chan, CAP_TYPE_CHAN_R, &chan_id, &dir);
    if (r != CAP_ERR_OK) return r;
    struct CapChannel* ch = &cap_channels[chan_id];
    cap_lock(&ch->lock);
    /* STATE if EITHER side is closed — the fake kernel checks both
     * (driver_closed || client_closed): an endpoint whose peer closed or
     * died cannot receive (the close event is the signal to stop). */
    int closed_side = ch->closed[dir] || ch->closed[1 - dir];
    cap_unlock(&ch->lock);
    if (closed_side) return CAP_ERR_STATE;

    /* kabi flags: bit0 REPLY, bit1 NO_REPLY. Transport flags: bit0 = NO_REPLY. */
    uint32_t tflags = (flags & CH_F_NO_REPLY) ? 0x1u : 0u;
    int rr = cap_send_msg(pid, chan, payload, payload_len, caps, n_caps,
                          tag, tflags);
    if (rr == 0) return CAP_ERR_OK;
    if (rr == CAP_EAGAIN) {
        /* Queue full → BLOCK: park the caller on this channel (process.c's
         * strong cap_wait_chans — the resume re-runs SYS_SLS_CHAN_SEND
         * with the same request, which now finds space; a re-run after the
         * peer closed/died fails CAP_ERR_STATE instead, so a blocked
         * sender never hangs on a dead peer; a re-run after the deadline
         * tick returns CAP_ERR_TIMEOUT here). A deadline that has already
         * passed returns CAP_ERR_TIMEOUT without re-parking. Noreturn when
         * it parks; the weak default / no-runnable case falls through to
         * chan_map_err(CAP_EAGAIN) = CAP_ERR_TIMEOUT below (nothing
         * enqueued — cap_send_msg failed before mutating anything). */
        if (deadline != 0 && kernel_tick_counter >= deadline)
            return CAP_ERR_TIMEOUT;   /* deadline elapsed; still full */
        cap_wait_chans(&chan_id, 1, req, SYS_SLS_CHAN_SEND, deadline);
    }
    return chan_map_err(rr);
}

/* ─── k_chan_close ───────────────────────────────────────────────────────────
 * Close the caller's endpoint (by its CHAN_R or CHAN_W slot). Idempotent
 * (spec §6.1). Marks the endpoint closed (further sends/recvs fail with
 * CAP_ERR_STATE) and queues a CLOSE event for the peer, delivered once its
 * message queue drains. */
int k_chan_close(uint32_t pid, uint16_t chan, uint16_t reason, uint32_t detail) {
    uint32_t chan_id;
    int dir;
    int r = chan_resolve(pid, chan, 0, &chan_id, &dir);   /* either endpoint */
    if (r != CAP_ERR_OK) return r;
    struct CapChannel* ch = &cap_channels[chan_id];
    cap_lock(&ch->lock);
    if (ch->closed[dir]) {
        cap_unlock(&ch->lock);
        return CAP_ERR_OK;   /* idempotent */
    }
    ch->closed[dir] = 1;
    ch->close_evt[1 - dir] = 1;        /* the peer observes the close */
    ch->close_reason[1 - dir] = reason;
    ch->close_detail[1 - dir] = detail;
    cap_unlock(&ch->lock);
    /* Wake any process parked in k_chan_wait (TIMEOUT_NONE) on this
     * channel: the CLOSE event just queued for the peer is exactly what it
     * is waiting for — same wake-then-handoff pattern as cap_send_msg
     * after an enqueue (the peer observes the close before the closer's
     * syscall even returns to ring-3). No-op when nobody is parked; the
     * idempotent early-return above means the wake fires once per close. */
    cap_wake_chan(chan_id);
    cap_maybe_handoff();
    return CAP_ERR_OK;
}

/* ─── k_cap_info ─────────────────────────────────────────────────────────────
 * Introspect one of the caller's own caps (capability-layer spec §3.5).
 * MEM: base = object's physical base, len = npages × 4096. CHAN: base/len
 * are 0 (a channel is not a region). */
int k_cap_info(uint32_t pid, uint16_t handle, struct SLSCapInfoOut* out) {
    if (!out) return CAP_ERR_PROTO;
    out->ty = 0;
    out->rights = 0;
    out->flags = 0;
    out->base = 0;
    out->len = 0;
    int ti = chan_table_for_pid(pid);
    if (ti < 0) return CAP_ERR_NOTFOUND;
    if (handle >= CAP_TABLE_ENTRIES) return CAP_ERR_RANGE;
    uint64_t w = cap_tables[ti].slots[handle].word;
    if (!chan_word_valid(w)) return CAP_ERR_REVOKED;
    out->ty = (uint16_t)((w >> CAP_TYPE_SHIFT) & CAP_TYPE_MASK);
    out->rights = (uint16_t)((w >> CAP_PERM_SHIFT) & CAP_PERM_MASK);
    uint32_t obj_id = (uint32_t)((w >> CAP_OBJ_SHIFT) & CAP_OBJ_MASK);
    if (obj_id < CAP_OBJECT_MAX) {
        struct CapObject* o = &cap_objects[obj_id];
        if (o->active && (out->ty == CAP_TYPE_MEM || out->ty == CAP_TYPE_DEV)) {
            /* MEM: object base/len. DEV: the region's physical base and
             * size — drivers introspect their MMIO region before mapping. */
            out->base = o->phys_base;
            out->len = (uint64_t)o->npages * 4096u;
        }
    }
    return CAP_ERR_OK;
}

/* ─── k_io_in / k_io_out (driver SDK ABI v0.1 §4.2) ─────────────────────────
 * Resolve the caller's CAP_TYPE_IO slot and execute a mediated port
 * access. index is relative to the cap's port base (OBJ field); the cap's
 * LEN field is the port count, so index + size <= LEN or CAP_ERR_RANGE.
 * R (0x01) is required for in, W (0x02) for out. The actual in/out runs
 * through the cap_io_read/cap_io_write hooks (weak no-ops in cap.c; real
 * instructions in arch/x86/user_paging.c; fake port map in host tests). */
static int io_resolve(uint32_t pid, uint16_t slot, uint8_t want_perm,
                      uint16_t index, uint8_t size, uint16_t* out_port) {
    int ti = chan_table_for_pid(pid);
    if (ti < 0) return CAP_ERR_NOTFOUND;
    if (slot >= CAP_TABLE_ENTRIES) return CAP_ERR_RANGE;
    uint64_t w = cap_tables[ti].slots[slot].word;
    if (!chan_word_valid(w)) return CAP_ERR_REVOKED;
    if (((w >> CAP_TYPE_SHIFT) & CAP_TYPE_MASK) != CAP_TYPE_IO)
        return CAP_ERR_TYPE;
    uint32_t perms = (uint32_t)((w >> CAP_PERM_SHIFT) & CAP_PERM_MASK);
    if (!(perms & want_perm)) return CAP_ERR_RIGHTS;
    uint32_t base = (uint32_t)((w >> CAP_OBJ_SHIFT) & CAP_OBJ_MASK);
    uint32_t count = (uint32_t)((w >> CAP_LEN_SHIFT) & CAP_LEN_MASK);
    if ((uint32_t)index + (uint32_t)size > count) return CAP_ERR_RANGE;
    *out_port = (uint16_t)(base + index);
    return CAP_ERR_OK;
}

int k_io_in(uint32_t pid, uint16_t slot, uint16_t index, uint8_t size,
            uint32_t* out_val) {
    if (!out_val) return CAP_ERR_PROTO;
    if (size != 1 && size != 2 && size != 4) return CAP_ERR_RANGE;
    uint16_t port = 0;
    int r = io_resolve(pid, slot, CAP_PERM_R, index, size, &port);
    if (r != CAP_ERR_OK) return r;
    *out_val = cap_io_read(port, size);
    return CAP_ERR_OK;
}

int k_io_out(uint32_t pid, uint16_t slot, uint16_t index, uint8_t size,
             uint32_t val) {
    if (size != 1 && size != 2 && size != 4) return CAP_ERR_RANGE;
    uint16_t port = 0;
    int r = io_resolve(pid, slot, CAP_PERM_W, index, size, &port);
    if (r != CAP_ERR_OK) return r;
    cap_io_write(port, size, val);
    return CAP_ERR_OK;
}

/* ─── k_dev_mmap (driver SDK ABI v0.1 §4.1) ────────────────────────────────
 * Map a CAP_TYPE_DEV cap (an object-backed MMIO region) into the caller's
 * address space. Window logic mirrors cap_map(): hint honored when
 * 4-KiB-aligned, free of other mappings, at or above DEV_MMAP_WINDOW_BASE,
 * and inside the user half; a zero/busy hint picks the first free window
 * scanned upward from DEV_MMAP_WINDOW_BASE.
 *
 * DEV_MMAP_WINDOW_BASE is deliberately ABOVE the kernel's 0-4 GiB identity
 * map: sidecar syscalls run with the caller's CR3 active, and the user PML4
 * shares that identity map by pointer (clone_kernel_slots). A window below
 * 4 GiB replaces a kernel text/data page with the device's MMIO in the
 * ACTIVE page tables — observed under QEMU: a window at 0x100000 turned the
 * kernel's first text page into an NX BAR0 mapping and the very next
 * instruction fetch triple-faulted. Base 0x100000000 (4 GiB) is clear of
 * the identity map, the kernel stack (~0xe0000000), and the user binaries
 * at USER_PROC_CODE_BASE (0x400000000000).
 *
 * The same cap maps once: an existing map record for the object id
 * returns the original vaddr. Caching bits (WC/uncached) ride the cap
 * perms word into cap_arch_map_page, which the strong arch override
 * translates to PTE PWT/PCD. */
static int dev_mmaps_overlap(const struct CapTable* t, uint64_t vaddr,
                             uint32_t npages) {
    uint64_t lo = vaddr;
    uint64_t hi = vaddr + (uint64_t)npages * 4096u;
    for (int i = 0; i < CAP_MAP_MAX; i++) {
        const struct CapMap* m = &t->maps[i];
        if (!m->active) continue;
        uint64_t mlo = m->vaddr;
        uint64_t mhi = m->vaddr + (uint64_t)m->npages * 4096u;
        if (lo < mhi && mlo < hi) return 1;
    }
    return 0;
}

#define DEV_MMAP_USER_LIMIT  0x800000000000ULL   /* 47-bit user half */
#define DEV_MMAP_WINDOW_BASE 0x100000000ULL      /* above the 0-4 GiB identity map */

int k_dev_mmap(uint32_t pid, uint16_t slot, uint32_t flags,
               uint64_t vaddr_hint, uint64_t* out_vaddr) {
    if (!out_vaddr) return CAP_ERR_PROTO;
    *out_vaddr = CAP_NONE;
    if (flags & ~(DEV_MMAP_WC | DEV_MMAP_UNCACHED)) return CAP_ERR_RANGE;

    int ti = chan_table_for_pid(pid);
    if (ti < 0) return CAP_ERR_NOTFOUND;
    if (slot >= CAP_TABLE_ENTRIES) return CAP_ERR_RANGE;
    struct CapTable* t = &cap_tables[ti];
    uint64_t w = t->slots[slot].word;
    if (!chan_word_valid(w)) return CAP_ERR_REVOKED;
    if (((w >> CAP_TYPE_SHIFT) & CAP_TYPE_MASK) != CAP_TYPE_DEV)
        return CAP_ERR_TYPE;
    uint32_t perms = (uint32_t)((w >> CAP_PERM_SHIFT) & CAP_PERM_MASK);
    if (!(perms & (CAP_PERM_R | CAP_PERM_W))) return CAP_ERR_RIGHTS;

    uint32_t obj_id = (uint32_t)((w >> CAP_OBJ_SHIFT) & CAP_OBJ_MASK);
    if (obj_id >= CAP_OBJECT_MAX) return CAP_ERR_TYPE;
    struct CapObject* obj = &cap_objects[obj_id];
    if (!obj->active || obj->kind != CAP_OBJ_KIND_DEV) return CAP_ERR_TYPE;

    uint32_t off = (uint32_t)((w >> CAP_OFF_SHIFT) & CAP_OFF_MASK);
    uint32_t len = (uint32_t)((w >> CAP_LEN_SHIFT) & CAP_LEN_MASK);
    if (len == 0) return CAP_ERR_RANGE;
    if ((uint64_t)off + (uint64_t)len * 4096u > (uint64_t)obj->npages * 4096u)
        return CAP_ERR_RANGE;   /* cap window exceeds the region */

    /* Already mapped: the same object id has one live mapping. */
    for (int i = 0; i < CAP_MAP_MAX; i++) {
        const struct CapMap* m = &t->maps[i];
        if (m->active && m->obj_id == obj_id) {
            *out_vaddr = m->vaddr;
            return CAP_ERR_OK;
        }
    }

    /* Pick the window: hint honored when usable (and at/above the identity
     * map — a low hint would alias kernel text/data in the active PML4),
     * else scan from DEV_MMAP_WINDOW_BASE. */
    uint64_t vaddr = 0;
    if (vaddr_hint >= DEV_MMAP_WINDOW_BASE &&
        (vaddr_hint & 0xFFFULL) == 0 &&
        vaddr_hint + (uint64_t)len * 4096u <= DEV_MMAP_USER_LIMIT &&
        !dev_mmaps_overlap(t, vaddr_hint, len)) {
        vaddr = vaddr_hint;
    } else {
        for (vaddr = DEV_MMAP_WINDOW_BASE; vaddr < DEV_MMAP_USER_LIMIT;
             vaddr += 0x1000ULL) {
            if (dev_mmaps_overlap(t, vaddr, len)) continue;
            if (vaddr + (uint64_t)len * 4096u > DEV_MMAP_USER_LIMIT) break;
            break;
        }
    }

    uint64_t cr3 = cap_proc_cr3(pid);
    if (cr3 == 0) return CAP_ERR_STATE;   /* kernel context has no user PT */

    /* Map perms: cap R/W become PTE R/W; device memory is never
     * executable. Cache hints ride bits 4-5 of the perms word so the
     * strong arch hook can set PWT/PCD. */
    uint32_t map_perms = perms & (CAP_PERM_R | CAP_PERM_W);
    if (flags & DEV_MMAP_WC)       map_perms |= CAP_PERM_DEV_WC;
    if (flags & DEV_MMAP_UNCACHED) map_perms |= CAP_PERM_DEV_UC;

    uint64_t phys = obj->phys_base + off;
    for (uint32_t i = 0; i < len; i++) {
        int r = cap_arch_map_page(cr3, vaddr + (uint64_t)i * 4096u,
                                  phys + (uint64_t)i * 4096u, map_perms);
        if (r < 0) {
            for (uint32_t j = 0; j < i; j++)
                cap_arch_unmap_page(cr3, vaddr + (uint64_t)j * 4096u);
            cap_arch_tlb_flush();
            return CAP_ERR_NOMEM;
        }
    }
    cap_arch_tlb_flush();

    int rec = -1;
    for (int i = 0; i < CAP_MAP_MAX; i++) {
        if (!t->maps[i].active) { rec = i; break; }
    }
    if (rec < 0) return CAP_ERR_SPACE;   /* no map records left */
    t->maps[rec].obj_id = obj_id;
    t->maps[rec].cap_slot = slot;
    t->maps[rec].npages = (uint16_t)len;
    t->maps[rec].vaddr = vaddr;
    t->maps[rec].active = 1;

    *out_vaddr = vaddr;
    return CAP_ERR_OK;
}

/* ─── Syscall wrappers (311-315) ─────────────────────────────────────────────
 * Each unpacks the single request pointer (the sidecar's shim builds it)
 * and calls the kabi function above with cap_current_pid() as the caller.
 * Return values are the POSITIVE CAP_ERR_* codes, passed through verbatim. */
uint64_t sys_sls_chan_wait(struct SLSChanWaitRequest* req) {
    if (!req) return CAP_ERR_PROTO;
    req->out_idx = 0;
    req->out_kind = CH_KIND_NONE;
    uint64_t r = (uint64_t)k_chan_wait(cap_current_pid(), req->chans, req->n_chans,
                                       req->timeout_ns, &req->out_idx, &req->out_kind,
                                       (void*)req);
    return r;
}

uint64_t sys_sls_chan_recv(struct SLSChanRecvRequest* req) {
    if (!req) return CAP_ERR_PROTO;
    uint64_t r = (uint64_t)k_chan_recv(cap_current_pid(), req->chan, req->buf,
                                       req->buf_len, req->slots, req->n_slots,
                                       &req->out);
    return r;
}

uint64_t sys_sls_chan_send(struct SLSChanSendRequest* req) {
    if (!req) return CAP_ERR_PROTO;
    uint64_t r = (uint64_t)k_chan_send(cap_current_pid(), req->chan, req->tag,
                                       req->flags, req->payload, req->payload_len,
                                       req->caps, req->n_caps, req->timeout_ns,
                                       (void*)req);
    return r;
}

uint64_t sys_sls_chan_close(struct SLSChanCloseRequest* req) {
    if (!req) return CAP_ERR_PROTO;
    return (uint64_t)k_chan_close(cap_current_pid(), req->chan, req->reason,
                                  req->detail);
}

uint64_t sys_sls_cap_info(struct SLSCapInfoRequest* req) {
    if (!req) return CAP_ERR_PROTO;
    return (uint64_t)k_cap_info(cap_current_pid(), req->handle, &req->out);
}

uint64_t sys_sls_io_in(struct SLSIoInRequest* req) {
    if (!req) return CAP_ERR_PROTO;
    uint32_t val = 0;
    uint64_t r = (uint64_t)k_io_in(cap_current_pid(), req->slot, req->index,
                                   req->size, &val);
    req->value = val;
    return r;
}

uint64_t sys_sls_io_out(struct SLSIoOutRequest* req) {
    if (!req) return CAP_ERR_PROTO;
    return (uint64_t)k_io_out(cap_current_pid(), req->slot, req->index,
                              req->size, req->value);
}

uint64_t sys_sls_dev_mmap(struct SLSDevMmapRequest* req) {
    if (!req) return CAP_ERR_PROTO;
    uint64_t vaddr = CAP_NONE;
    uint64_t r = (uint64_t)k_dev_mmap(cap_current_pid(), req->slot, req->flags,
                                      req->vaddr_hint, &vaddr);
    req->out_vaddr = vaddr;
    return r;
}

/* ─── k_linux_forward / k_linux_deliver (E7 increment 3, §3.3 steps 5-7) ────
 * "Forwarding is the same shape as a blocking cap_recv" (§2.4), and this is
 * the pair that keeps the claim honest: k_chan_wait's poll/park discipline
 * with the polls and parks swapped into the two arms of ONE exchange —
 * post-then-park here, recv-then-apply on the resume re-run.
 *
 * The split is the security property, not a style choice: the FIRST trap
 * can produce only refusals (captured truth → errno), and the sidecar's rax
 * can only be produced by k_linux_deliver — reached only through
 * SYS_LINUX_TRAP_RESUME with the in-flight arm set (the dispatcher's I3
 * clause). A reply that arrives before the task parks (SMP: the sidecar
 * outran the park) is simply the head of the queue by the time the resume
 * runs — the channel is point-to-point FIFO and the post happened-before.
 *
 * Park-time values never live in these frames: cap_wait_chans may never
 * return (the woken peer's handoff switches away, the old chain abandoned
 * below), so what the resume must know travels in park_req AS A VALUE — the
 * expected reply num (mirroring k_chan_send's "park_req = &req" idiom
 * only in role, not form: the request struct itself died with the first
 * trap's frame, and the resume re-derives everything else from the table). */

/* Post AND PARK. Returns only on a refusal (a CAP status — Phase-3 CAP_E*
 * from the post, Phase-5 CAP_ERR_* from resolution; the dispatcher maps
 * BOTH families through linux_errno_from_cap, which total-functions both
 * by construction). Never reads a reply: on success the task is gone into
 * the park and the rax belongs to the resume arm. */
/* P1-A: the registration message. Posted on the GROUP pair because that is
 * the only channel the sidecar polls; its own ends are the ones the sidecar
 * must add. `far_r`/`far_w` are the SIDE CAR's slots, minted into its table
 * by cap_linux_thread_pair — passing the thread's slots here would make the
 * sidecar poll two channels that belong to someone else and never see the
 * thread's requests. No reply is expected or tolerated: a reply would carry
 * this tag into the parked leader's expected-num match and never match. */
int k_linux_thread_pair_announce(uint32_t leader_pid, uint32_t tid,
                                 uint16_t far_r, uint16_t far_w) {
    struct SLSLinuxSyscallRequest req;
    uint16_t ch_w = CAP_NONE, ch_r = CAP_NONE;
    int r;

    if (far_r == CAP_NONE || far_w == CAP_NONE) return CAP_ERR_PROTO;
    if (cap_linux_find_channels(leader_pid, &ch_w, &ch_r) != 0)
        return CAP_ERR_PROTO;
    for (uint32_t b = 0; b < (uint32_t)sizeof(req); b++)
        ((uint8_t*)&req)[b] = 0;
    req.num = LINUX_THREAD_PAIR_TAG;
    req.args[0] = (uint64_t)tid;
    req.args[1] = (uint64_t)far_r;
    req.args[2] = (uint64_t)far_w;
    r = cap_send_msg(leader_pid, ch_w, &req, sizeof(req), NULL, 0, 0, 0);
    return (r != 0) ? r : 0;
}

int k_linux_fork_announce(uint32_t parent_pid, uint32_t child_pid,
                          const char* child_name,
                          uint16_t far_r, uint16_t far_w) {
    struct SLSLinuxSyscallRequest req;
    uint8_t msg[sizeof(struct SLSLinuxSyscallRequest) + 48];
    uint16_t ch_w = CAP_NONE, ch_r = CAP_NONE;
    int r;
    uint32_t nlen = 0;

    if (far_r == CAP_NONE || far_w == CAP_NONE || !child_name)
        return CAP_ERR_PROTO;
    if (cap_linux_find_channels(parent_pid, &ch_w, &ch_r) != 0)
        return CAP_ERR_PROTO;
    for (uint32_t b = 0; b < (uint32_t)sizeof(req); b++)
        ((uint8_t*)&req)[b] = 0;
    req.num = LINUX_FORK_TAG;
    req.args[0] = (uint64_t)child_pid;
    req.args[1] = (uint64_t)far_r;
    req.args[2] = (uint64_t)far_w;
    for (uint32_t b = 0; b < (uint32_t)sizeof(req); b++)
        msg[b] = ((const uint8_t*)&req)[b];
    while (child_name[nlen] && nlen < 48) {
        msg[sizeof(struct SLSLinuxSyscallRequest) + nlen] =
            (uint8_t)child_name[nlen];
        nlen++;
    }
    r = cap_send_msg(parent_pid, ch_w, msg,
                     (uint32_t)sizeof(req) + nlen, NULL, 0, 0, 0);
    return (r != 0) ? r : 0;
}

int k_linux_exec_commit(uint32_t pid, uint64_t heap_base,
                        uint64_t heap_limit) {
    struct SLSLinuxSyscallRequest req;
    uint16_t ch_w = CAP_NONE, ch_r = CAP_NONE;
    uint32_t b;
    if (cap_linux_find_channels(pid, &ch_w, &ch_r) != 0)
        return CAP_ERR_PROTO;
    for (b = 0; b < (uint32_t)sizeof(req); b++)
        ((uint8_t*)&req)[b] = 0;
    req.num = LINUX_EXEC_COMMIT_TAG;
    req.args[0] = heap_base;
    req.args[1] = heap_limit;
    return cap_send_msg(pid, ch_w, &req, (uint32_t)sizeof(req),
                        NULL, 0, 0, 0);
}

int k_linux_stage_release(uint32_t pid) {
    struct SLSLinuxSyscallRequest req;
    uint16_t ch_w = CAP_NONE, ch_r = CAP_NONE;
    uint32_t b;
    if (cap_linux_find_channels(pid, &ch_w, &ch_r) != 0)
        return CAP_ERR_PROTO;
    for (b = 0; b < (uint32_t)sizeof(req); b++)
        ((uint8_t*)&req)[b] = 0;
    req.num = LINUX_STAGE_RELEASE_TAG;
    return cap_send_msg(pid, ch_w, &req, (uint32_t)sizeof(req),
                        NULL, 0, 0, 0);
}

int k_linux_forward(uint32_t pid, uint16_t ch_w, uint16_t ch_r,
                    const void* msg, uint32_t msg_len) {
    uint32_t chan_id;
    int dir;
    int r;
    /* The header's num, read BYTE-wise into a local: msg is a byte buffer
     * by contract (the dispatcher built it as a header plus attached
     * fd-class bytes), and this value is both the park's wake cookie and
     * nothing else — same no-alias, any-alignment discipline
     * linux_syscall_apply_reply applies to the channel payload. */
    uint64_t fwd_num;
    const uint8_t* m = (const uint8_t*)msg;
    uint32_t bi;

    if (!msg || msg_len < sizeof(struct SLSLinuxSyscallRequest))
        return CAP_ERR_PROTO;
    for (bi = 0; bi < 8; bi++) ((uint8_t*)&fwd_num)[bi] = m[bi];

    /* Resolve through the CHAN_R (reply) handle FIRST: the park registers
     * this channel id, and the reply's enqueue — not our post's — is what
     * must wake it. Resolving by the recv handle also refuses a wrong-type
     * / revoked slot before anything is posted (CAP_ERR_RIGHTS/REVOKED),
     * so a task with a broken channel hears it as an errno, not a hang. */
    r = chan_resolve(pid, ch_r, CAP_TYPE_CHAN_R, &chan_id, &dir);
    if (r != CAP_ERR_OK) return r;

    /* Step 5: post the message — the 72-byte description, plus attached
     * fd-class bytes when the dispatcher copied any (E7 increment 5).
     * cap_send_msg copies the payload into the channel's pool
     * synchronously — `msg`'s frame may die after
     * this and does die if the park switches (abandoned-frame rule).
     * Non-blocking by design, and safe to be: this channel's ONLY writer is
     * the one task forwarding on it, and that task is parked between post
     * and reply — the inbound queue cannot be full at post time (cap.h's
     * invariant). A failure here is therefore a real one — endpoint closed
     * under us, payload pool exhausted (CAP_ENOSPC happens only between
     * here and a peer's drain — bounded by the pool, not by trust, §3.6) —
     * and deserves its mapped errno rather than a park nothing wakes. */
    r = cap_send_msg(pid, ch_w, msg, msg_len, NULL, 0, 0, 0);
    if (r != 0) return r;   /* CAP_E* family; mapped by the dispatcher */

    /* Park, and keep parking. cap_wait_chans returns: noreturn when the
     * wake's handoff switches us away (common case — the sidecar parks on
     * this channel awaiting exactly this message); 1 from its in-kernel hlt
     * path (nobody runnable to produce a reply — re-park, k_chan_wait's
     * shape, console/IRQ drains already ran inside); 0 only where no park
     * is possible at all (kernel context / host weak default) — a
     * retryable "not answered yet", which the map reads as -EAGAIN. */
    for (;;) {
        if (!cap_wait_chans(&chan_id, 1, (void*)(uintptr_t)fwd_num,
                            SYS_LINUX_TRAP_RESUME, 0))
            return CAP_EAGAIN;
    }
}

/* THE REPLY ARM — reached only as cap_recv_resume's re-run of a parked
 * forward (SYS_LINUX_TRAP_RESUME + the armed park_syscall, checked by the
 * dispatcher before this is called). Recvs into LOCALS (this frame is the
 * resume's own, freshly built — no cross-park lifetime), validates and
 * applies the reply through the pure §5.7 path, and re-parks on a spurious
 * wake with the SAME expected num so the echo check is identical whether
 * the reply came on the first wake or the third. Returns the final Linux
 * rax: the sidecar's value, an errno-mapped refusal, or -EAGAIN if even
 * the re-park is impossible.
 *
 * E7 increment 12 (§10.13's step 3) widens the recv to the three shapes
 * the contract names. The buffer is header + the write-chunk mirror (a
 * reply with a payload hitting an exactly-72 buffer would be CAP_ERR_BUFSZ
 * forever under the no-loss rule — a wedge, not an error), and the STAGED
 * destination (process.h's reply_stage_*, set by this request's own first
 * trap and consumed HERE — read into locals, then cleared, before any
 * branch, so every path below leaves the stage empty) is what the copy-in
 * aims with: the payload lands where the FIRST trap said, never where the
 * reply says. The three shapes:
 *   1. 72 bytes — the plain reply, unchanged. A SUCCESS (status 0) on a
 *      request that staged an owed payload is refused -EPROTO: answering
 *      0 while the caller's out-pointer keeps stack garbage is the silent
 *      lie the whole seam exists to prevent (the twin of service()'s
 *      bound — neither end alone is load-bearing).
 *   2. 72 + n with a stage for THIS request, n within the staged clamp,
 *      a header echoing this num, status 0, and a ret the shape predicate
 *      says fits the number (one truth): apply, then copy n bytes in
 *      through linux_user_copy_in's two-phase walk, then rax = the
 *      apply's value (0 for the sig numbers, n for count-truth read).
 *      A copy refusal is -EFAULT after apply — nothing was written
 *      (two-phase), and the rax is discarded: the task hears the truth
 *      about ITS pointer, never a success that only half-happened.
 *   3. anything else — -CAP_ERR_PROTO (payload on a number with no reply
 *      plan, n beyond the clamp, payload on an errno reply, a ret the
 *      number contradicts, an echo that misses).
 * Frame note: the buffer is ~1 KiB on this resume path by the contract's
 * own arithmetic; the per-frame local (never a static) is what keeps SMP
 * deliveries independent, and stack_frame_budget_check is the teeth. */
uint64_t k_linux_deliver(uint32_t pid, uint16_t ch_r, uint64_t expect_num) {
    uint32_t chan_id;
    int dir;
    int r = chan_resolve(pid, ch_r, CAP_TYPE_CHAN_R, &chan_id, &dir);
    if (r != CAP_ERR_OK)
        return (uint64_t)(int64_t)linux_errno_from_cap(r);

    for (;;) {
        struct SLSLinuxSyscallRequest req;
        struct SLSChanRecvOut out;
        uint8_t small_buf[sizeof(struct SLSLinuxSyscallRequest)
                          + LINUX_FD_WRITE_CHUNK];
        /* Staged replies (execve image, file-backed mmap) carry only a
         * 16-byte physical descriptor; the bytes stay in the sidecar's
         * identity-mapped arena until the kernel consumes them. */
        uint8_t* rbuf = small_buf;
        uint32_t rbuf_cap = (uint32_t)sizeof small_buf;
        int rr;
        rr = k_chan_recv(pid, ch_r, rbuf, rbuf_cap, NULL, 0, &out);

        if (rr == CAP_ERR_OK) {
            uint32_t n, i;
            struct ProcessDescriptor *pd = 0;
            int staged = 0;
            uint64_t sva = 0;
            uint32_t slen = 0;
            uint8_t skind = 0;   /* step 4: LINUX_STAGE_* — what the    */
            uint32_t saux = 0;   /* payload IS before the copy-in       */
            uint64_t sva2 = 0;   /* M1: the network reply's second      */
            uint32_t slen2 = 0;  /* destination (accept addrlen /       */
            uint64_t sva3 = 0;   /* recvfrom sockaddr) and third        */

            if (out.kind == CH_KIND_CLOSE) {
                /* The sidecar closed the endpoint or died (its teardown
                 * queues CLOSE for the peer): the partner is gone — the
                 * map's CAP_ERR_TARGET reads -ESRCH, "no such process",
                 * which is what a POSIX error path wants here. */
                return (uint64_t)(int64_t)linux_errno_from_cap(CAP_ERR_TARGET);
            }
            if (out.kind != CH_KIND_MSG ||
                out.len < sizeof(struct SLSLinuxSyscallRequest))
                return (uint64_t)(int64_t)linux_errno_from_cap(CAP_ERR_PROTO);
            n = out.len - (uint32_t)sizeof(struct SLSLinuxSyscallRequest);

            /* Consume the stage — BEFORE any branch below — so apply,
             * copy and every refusal all leave it empty (the consume
             * half of the four-place lifecycle; slot reuse is the
             * fourth). The stage only counts when it belongs to THIS
             * request's num: a stage under another number is the stale
             * state the clears exist for, never a destination. */
            for (i = 0; i < (uint32_t)PROC_MAX; i++) {
                if (proc_table[i].active && proc_table[i].pid == pid) {
                    pd = &proc_table[i];
                    break;
                }
            }
            if (pd && pd->reply_stage_valid &&
                pd->reply_stage_num == expect_num) {
                staged = 1;
                sva = pd->reply_stage_va;
                slen = pd->reply_stage_len;
                skind = pd->reply_stage_kind;
                saux = pd->reply_stage_aux;
                sva2 = pd->reply_stage_va2;
                slen2 = pd->reply_stage_len2;
                sva3 = pd->reply_stage_va3;
            }
            if (pd) {
                pd->reply_stage_valid = 0;
                pd->reply_stage_num = 0;
                pd->reply_stage_va = 0;
                pd->reply_stage_len = 0;
                pd->reply_stage_kind = 0;
                pd->reply_stage_aux = 0;
                pd->reply_stage_va2 = 0;
                pd->reply_stage_len2 = 0;
                pd->reply_stage_va3 = 0;
            }

            /* P1-E async SIGCHLD: a pending handler is delivered on top of a
             * parked forward (poll/read) whose normal reply plan has no
             * 80-byte stage. The sidecar marks that reply with a status word
             * and echoes the parked request number; accept it before the
             * ordinary staged-shape checks and route it through the same
             * signal-frame apply tkill uses. */
            if (n == LINUX_SIGDELIVER_BYTES) {
                uint64_t hdr_num = 0;
                uint64_t hdr_ret = 0;
                int32_t hdr_status = 0;
                const uint8_t *b = rbuf;
                for (i = 0; i < 8; i++)
                    hdr_num |= (uint64_t)b[i] << (8 * i);
                for (i = 0; i < 8; i++)
                    hdr_ret |= (uint64_t)b[56 + i] << (8 * i);
                for (i = 0; i < 4; i++)
                    hdr_status |= (int32_t)((uint32_t)b[64 + i] << (8 * i));
                if (hdr_status == LINUX_SIGFRAME_REPLY_STATUS) {
                    if (hdr_num != expect_num || hdr_ret != 0)
                        return (uint64_t)(int64_t)linux_errno_from_cap(
                            CAP_ERR_PROTO);
                    if (!pd)
                        return (uint64_t)(int64_t)linux_errno_from_cap(
                            CAP_ERR_TARGET);
                    /* A handler delivered on top of a parked read/poll/epoll
                     * interrupts that syscall. Linux ABI for the saved user
                     * context: without SA_RESTART the syscall returns -EINTR
                     * after the handler; with SA_RESTART the handler returns
                     * to the 2-byte `syscall` instruction and the syscall
                     * runs again with RAX restored to its number. */
                    if (hdr_num == LINUX_READ || hdr_num == LINUX_POLL ||
                        hdr_num == LINUX_EPOLL_PWAIT) {
                        const uint8_t *reqb = rbuf +
                            sizeof(struct SLSLinuxSyscallRequest);
                        uint64_t sflags = 0;
                        for (i = 0; i < 8; i++)
                            sflags |= (uint64_t)reqb[32 + i] << (8 * i);
                        if (sflags & LINUX_SA_RESTART) {
                            pd->park_ctx.rax = hdr_num;
                            pd->park_ctx.rcx -= 2;
                        } else {
                            pd->park_ctx.rax =
                                (uint64_t)(int64_t)(-LINUX_EINTR);
                        }
                    }
                    /* E7 increment 44: the ordinary rt_sigprocmask unblock
                     * delivers a revealed pending handler directly. The
                     * sidecar already moved its mask and sent the handler
                     * frame; write the oldset from the kernel's staged mask
                     * and then enter the handler through the same apply as
                     * tkill. The frame's uc_sigmask carries new_mask, so
                     * linux_sig_reply_prepare commits the handler's mask. */
                    if (expect_num == LINUX_RT_SIGPROCMASK &&
                        pd->linux_sig_mask_stage_valid) {
                        uint64_t old = pd->linux_sig_mask_stage_old;
                        uint64_t dst = pd->linux_sig_mask_stage_dst;
                        int was_probe = pd->linux_sig_mask_stage_probe;
                        /* Ordinary 14 stages its oldset in the REPLY plan
                         * (the fault window stages it here); accept either
                         * destination for the oldset write. */
                        if (dst == 0 && staged) dst = sva;
                        pd->linux_sig_mask_stage_valid = 0;
                        pd->linux_sig_mask_stage_probe = 0;
                        pd->linux_sig_mask_stage_old   = 0;
                        pd->linux_sig_mask_stage_new   = 0;
                        pd->linux_sig_mask_stage_dst   = 0;
                        if (was_probe)
                            return (uint64_t)(int64_t)(-LINUX_EPROTO);
                        if (dst != 0 &&
                            linux_user_copy_in((const uint8_t *)&old,
                                               pd->cr3, dst,
                                               LINUX_SIGSET_BYTES) != 0)
                            return (uint64_t)(int64_t)(-LINUX_EFAULT);
                    }
                    return (uint64_t)(int64_t)
                        linux_sig_reply_apply(pd, rbuf + sizeof(struct SLSLinuxSyscallRequest),
                                              n);
                }
            }

            if (n == 0) {
                /* Shape 1 — the plain 72-byte reply, unchanged: apply is
                 * still the only producer of this task's rax, and its
                 * size/echo checks run against something the sidecar did
                 * not write (the rebuilt request below). The one NEW
                 * refusal: a success on a request that staged an owed
                 * payload never wrote it back — the silent lie by
                 * another name, refused here where both halves of the
                 * exchange are visible. An errno reply (status != 0)
                 * owes no payload and passes untouched. */
                if (staged) {
                    int32_t status = 0;
                    const uint8_t *sb = rbuf
                        + 64; /* offsetof(SLSLinuxSyscallRequest, status) */
                    for (i = 0; i < 4; i++)
                        status |= (int32_t)((uint32_t)sb[i] << (8 * i));
                    /* …unless zero bytes IS the whole answer: read at EOF
                     * and getdents64 at end-of-directory are count-truth
                     * successes whose count is 0 (linux_reply_zero_ok).
                     * The rule then bites only where a fixed struct was
                     * owed and none arrived. */
                    if (status == 0 &&
                        !linux_reply_zero_ok(expect_num))
                        return (uint64_t)(int64_t)linux_errno_from_cap(
                            CAP_ERR_PROTO);
                }
                linux_syscall_describe(&req, expect_num, NULL);
                {
                    uint64_t rax = linux_syscall_apply_reply(
                        &req, rbuf, (uint64_t)out.len);
                    /* E7 increment 29b: rt_sigreturn's answer is not a
                     * return value — the task resumes in the INTERRUPTED
                     * context, which only the kernel can rebuild (the frame
                     * is in the task's own pages). But the sidecar's 15 arm
                     * owns the MASK, so the gate is ITS answer, not "the rax
                     * is not -EPROTO": status 0 says it put `saved_mask` back
                     * and nonzero says it refused (no handler was entered),
                     * and restoring a frame under a refusal would return the
                     * task into a context whose mask was never unwound while
                     * silently discarding the errno the sidecar meant it to
                     * hear. linux_sig_return_reply_ok names that single
                     * condition, so the refusal falls through to `return rax`
                     * — which IS that errno — with the frame untouched. */
                    /* E7 increment 34: the tagged reveal probe's answer.
                     * The kernel answered the MASK of a trap handler's 14
                     * itself (increment 33); what it forwarded was only the
                     * half the sidecar owns — the pending set and the
                     * dispositions that decide what unblocking a pending
                     * signal means — so this reply is a verdict, not a
                     * value: status 0 is "the reveal ran", and the task's
                     * answer is the mask and the oldset the kernel holds.
                     * Anything else (E_NOSYS for a reveal this v1 cannot
                     * perform, or -EPROTO from a malformed answer) is the
                     * refusal the task hears, with NOTHING moved — not the
                     * oldset, not the mask. Only on consent are they
                     * written, oldset first, so a bad pointer is -EFAULT
                     * with the mask where it was. */
                    if (expect_num == LINUX_RT_SIGPROCMASK && pd &&
                        pd->linux_sig_mask_stage_valid) {
                        uint64_t old = pd->linux_sig_mask_stage_old;
                        uint64_t nm  = pd->linux_sig_mask_stage_new;
                        uint64_t dst = pd->linux_sig_mask_stage_dst;
                        int was_probe = pd->linux_sig_mask_stage_probe;
                        pd->linux_sig_mask_stage_valid = 0;
                        pd->linux_sig_mask_stage_probe = 0;
                        pd->linux_sig_mask_stage_old   = 0;
                        pd->linux_sig_mask_stage_new   = 0;
                        pd->linux_sig_mask_stage_dst   = 0;
                        if (rax != 0) return rax;
                        if (dst != 0 &&
                            linux_user_copy_in((const uint8_t *)&old,
                                               pd->cr3, dst,
                                               LINUX_SIGSET_BYTES) != 0)
                            return (uint64_t)(int64_t)(-LINUX_EFAULT);
                        pd->linux_sig_mask = nm;
                        kernel_serial_printf(
                            "[E7] rt_sigprocmask: committed mask %lx\n",
                            (unsigned long)nm);
                        if (was_probe)
                            kernel_serial_printf(
                                "[E7] fault handler unmask: mask %lx, the reveal ran inside the handler\n",
                                (unsigned long)nm);
                        return 0;
                    }
                    if (expect_num == LINUX_RT_SIGRETURN) {
                        /* E7 increment 32: a FAULT-delivered handler's
                         * return has no sidecar delivery behind it — the
                         * trap entered that handler — so the sidecar's 15
                         * arm answers EINVAL, truthfully for its own model
                         * and uselessly here. The kernel holds the frame and
                         * moved no sidecar mask, so it is the authority for
                         * this one return; linux_sig_fault_return_ok names
                         * exactly that case (a trap frame plus exactly that
                         * refusal), and every other answer falls through to
                         * the gate below unchanged. */
                        if (pd &&
                            linux_sig_fault_return_ok(
                                pd->linux_sig_active,
                                pd->linux_sig_fault_active, rax,
                                req.status))
                            return (uint64_t)(int64_t)
                                linux_sig_return_apply(pd);
                        if (!linux_sig_return_reply_ok(expect_num, rax,
                                                       req.status))
                            return rax;   /* the sidecar refused: its errno */
                        if (!pd)
                            return (uint64_t)(int64_t)linux_errno_from_cap(
                                CAP_ERR_TARGET);
                        return (uint64_t)(int64_t)
                            linux_sig_return_apply(pd);
                    }
                    return rax;
                }
            }

            /* Shape 2 (and the arms that make shape 3): 72 + n. Every
             * field the shape depends on is read BYTE-wise (channel
             * payload, any alignment — apply's own idiom), and every
             * check runs BEFORE apply or a single byte is written:
             * a refusal below mutates nothing. */
            {
                uint64_t hdr_num = 0, hdr_ret = 0;
                int32_t hdr_status = 0;
                const uint8_t *b = rbuf;

                if (!staged || n > slen)
                    return (uint64_t)(int64_t)linux_errno_from_cap(
                        CAP_ERR_PROTO);   /* payload with no reply plan, or
                                          * beyond the staged clamp */
                for (i = 0; i < 8; i++)
                    hdr_num |= (uint64_t)b[i] << (8 * i);
                for (i = 0; i < 8; i++)
                    hdr_ret |= (uint64_t)b[56 + i] << (8 * i);
                for (i = 0; i < 4; i++)
                    hdr_status |= (int32_t)((uint32_t)b[64 + i] << (8 * i));
                if (hdr_num != expect_num || hdr_status != 0 ||
                    !linux_reply_shape_ok(expect_num, hdr_ret, n))
                    return (uint64_t)(int64_t)linux_errno_from_cap(
                        CAP_ERR_PROTO);   /* a misrouted header, an errno
                                          * reply that still carried bytes,
                                          * or a ret this number contradicts */
            }
            linux_syscall_describe(&req, expect_num, NULL);
            {
                uint64_t rax = linux_syscall_apply_reply(
                    &req, rbuf, (uint64_t)sizeof(struct
                                                SLSLinuxSyscallRequest));
                const uint8_t *pay = rbuf +
                    (uint32_t)sizeof(struct SLSLinuxSyscallRequest);
                uint32_t dlen;
                /* apply re-enforces the echo (J2's order is untouched);
                 * its only refusal in this shape is -EPROTO, and a copy
                 * must never run for a reply apply did not accept. */
                if (rax == (uint64_t)(int64_t)(-LINUX_EPROTO))
                    return rax;
                /* E7 step 4 (the file class): the payload's SHAPE decides
                 * what crosses into the child. RAW is increment 12's rule
                 * unchanged (the bytes land verbatim — read's data and the
                 * sig class's structs). STAT and DENTS are the two shapes
                 * where the KERNEL holds the Linux layout: the sidecar's
                 * compact Stat is serialized here, and the sidecar's name
                 * list is packed into d_reclen-padded records here — the
                 * sidecar never sees (and never lies about) a reclen. The
                 * copy-in is the same validate-then-write walker for all
                 * three: a bad destination writes nothing and answers
                 * -EFAULT, the task hearing the truth about its pointer.
                 * getdents64's rax is the KERNEL's packed byte count —
                 * never the sidecar's — and the cursor advances only by
                 * entries actually packed (a short getdents is legal; the
                 * caller loops, and end-of-directory is 0 bytes, 0 entries). */
                if (skind == LINUX_STAGE_ACCEPT) {
                    /* M1: 16-byte sockaddr_in at the staged address,
                     * then the u32 addrlen at the second destination.
                     * The sidecar always sends the full trailer; the
                     * shape rule already refused any other length. */
                    if (n != LINUX_NET_ADDR_BYTES ||
                        (sva2 && slen2 != 4))
                        return (uint64_t)(int64_t)(-LINUX_EPROTO);
                    if (linux_user_copy_in(pay, pd->cr3, sva,
                                           LINUX_SOCKADDR_IN_BYTES) != 0)
                        return (uint64_t)(int64_t)(-LINUX_EFAULT);
                    if (sva2 && linux_user_copy_in(
                            pay + LINUX_SOCKADDR_IN_BYTES, pd->cr3,
                            sva2, 4) != 0)
                        return (uint64_t)(int64_t)(-LINUX_EFAULT);
                    return rax;
                }
                if (skind == LINUX_STAGE_RECVFROM) {
                    /* M1: data first, then the same 20-byte trailer.
                     * ret is the data count (shape-checked), so the
                     * kernel only has to refuse a payload whose split
                     * disagrees with the stage, then write each part. */
                    if (n < LINUX_NET_ADDR_BYTES ||
                        (sva2 && slen2 != LINUX_SOCKADDR_IN_BYTES))
                        return (uint64_t)(int64_t)(-LINUX_EPROTO);
                    dlen = n - LINUX_NET_ADDR_BYTES;
                    if (dlen > saux)
                        return (uint64_t)(int64_t)(-LINUX_EPROTO);
                    if (dlen != 0 &&
                        linux_user_copy_in(pay, pd->cr3, sva, dlen) != 0)
                        return (uint64_t)(int64_t)(-LINUX_EFAULT);
                    if (sva2 && linux_user_copy_in(
                            pay + dlen, pd->cr3, sva2,
                            LINUX_SOCKADDR_IN_BYTES) != 0)
                        return (uint64_t)(int64_t)(-LINUX_EFAULT);
                    if (sva3 && linux_user_copy_in(
                            pay + dlen + LINUX_SOCKADDR_IN_BYTES, pd->cr3,
                            sva3, 4) != 0)
                        return (uint64_t)(int64_t)(-LINUX_EFAULT);
                    return rax;
                }
                /* P1-E execve: the payload is a compact ELF64 image. The
                 * apply maps it into a fresh address space and sysrets at
                 * the new entry; it returns only on refusal. */
                if (skind == LINUX_STAGE_EXEC) {
                    uint64_t kaddr = 0;
                    uint32_t ilen = 0;
                    if (!pd)
                        return (uint64_t)(int64_t)linux_errno_from_cap(
                            CAP_ERR_TARGET);
                    if (!linux_stage_desc_decode(pay, n, 64u,
                                                 LINUX_EXEC_IMAGE_CAP,
                                                 &kaddr, &ilen))
                        return (uint64_t)(int64_t)(-LINUX_EPROTO);
                    {
                        int er = linux_exec_apply(
                            pd, (const uint8_t*)(uintptr_t)kaddr, ilen);
                        kernel_serial_printf(
                            "[E7] execve apply refused: pid=%u len=%u err=%d\n",
                            pd->pid, (unsigned)ilen, er);
                        (void)k_linux_stage_release(pd->pid);
                        return (uint64_t)(int64_t)er;
                    }
                }
                if (skind == LINUX_STAGE_MMAP) {
                    uint64_t kaddr = 0;
                    uint32_t flen = 0;
                    if (!pd)
                        return (uint64_t)(int64_t)linux_errno_from_cap(
                            CAP_ERR_TARGET);
                    if (!pd->mem_stage_valid ||
                        pd->mem_stage_num != LINUX_MMAP ||
                        (pd->mem_stage_a3 & LINUX_MAP_ANONYMOUS))
                        return (uint64_t)(int64_t)(-LINUX_EPROTO);
                    if (!linux_stage_desc_decode(pay, n, 0u,
                                                 LINUX_MMAP_FILE_CAP,
                                                 &kaddr, &flen))
                        return (uint64_t)(int64_t)(-LINUX_EPROTO);
                    pd->mmap_file_kaddr = kaddr;
                    pd->mmap_file_len   = flen;
                    pd->mmap_file_valid = 1;
                    return rax;
                }
                /* E7 increment 28 (P1-C's wire-up): the payload is not owed
                 * to a pointer — it is the sidecar's instruction to RUN a
                 * handler. No byte is copied to the task here: the arm
                 * below builds the frame, writes it through the validated
                 * copy against the task's own cr3, installs the entry
                 * context into the park and resumes DELIVERING (or returns
                 * a refusal with the task's memory untouched). A null pd
                 * means the task died between the post and the reply: the
                 * same -ESRCH a closed endpoint answers with. */
                if (skind == LINUX_STAGE_SIGFRAME) {
                    if (n != LINUX_SIGDELIVER_BYTES)
                        return (uint64_t)(int64_t)(-LINUX_EPROTO);
                    if (!pd)
                        return (uint64_t)(int64_t)linux_errno_from_cap(
                            CAP_ERR_TARGET);
                    return (uint64_t)(int64_t)
                        linux_sig_reply_apply(pd, pay, n);
                }
                if (skind == LINUX_STAGE_STAT) {
                    uint8_t sbuf[LINUX_STAT_BYTES];
                    if (n != LINUX_STAT_PAYLOAD_BYTES)
                        return (uint64_t)(int64_t)(-LINUX_EPROTO);
                    linux_stat_bytes(pay, sbuf);
                    if (linux_user_copy_in(sbuf, pd->cr3, sva,
                                           LINUX_STAT_BYTES) != 0)
                        return (uint64_t)(int64_t)(-LINUX_EFAULT);
                    return rax;   /* the stat's own 0 */
                }
                if (skind == LINUX_STAGE_DENTS) {
                    uint8_t dbuf[LINUX_DIRENT_USER_CAP];
                    uint32_t fitted = 0;
                    int packed = linux_dirent_pack(pay, n, saux,
                                                   linux_group_dir_pos(pd),
                                                   dbuf, &fitted);
                    if (packed < 0)
                        return (uint64_t)(int64_t)(-LINUX_EPROTO);
                    if (packed > 0 &&
                        linux_user_copy_in(dbuf, pd->cr3, sva,
                                           (uint32_t)packed) != 0)
                        return (uint64_t)(int64_t)(-LINUX_EFAULT);
                    linux_group_add_dir_pos(pd, fitted);
                    return (uint64_t)(uint32_t)packed;
                }
                if (skind == LINUX_STAGE_RECVMSG) {
                    if (n > saux || (sva2 && slen2 != 4))
                        return (uint64_t)(int64_t)(-LINUX_EPROTO);
                    if (n != 0 && linux_user_copy_in(pay, pd->cr3, sva, n) != 0)
                        return (uint64_t)(int64_t)(-LINUX_EFAULT);
                    if (sva2) {
                        uint8_t z[4] = {0, 0, 0, 0};
                        if (linux_user_copy_in(z, pd->cr3, sva2, 4) != 0)
                            return (uint64_t)(int64_t)(-LINUX_EFAULT);
                    }
                    return rax;
                }
                if (skind == LINUX_STAGE_SOCKOPT || skind == LINUX_STAGE_SOCKNAME) {
                    if (n < 4 || (sva2 && slen2 != 4))
                        return (uint64_t)(int64_t)(-LINUX_EPROTO);
                    dlen = n - 4;
                    if (dlen > saux || (sva == 0 && dlen != 0))
                        return (uint64_t)(int64_t)(-LINUX_EPROTO);
                    if (dlen != 0 &&
                        linux_user_copy_in(pay, pd->cr3, sva, dlen) != 0)
                        return (uint64_t)(int64_t)(-LINUX_EFAULT);
                    if (sva2 && linux_user_copy_in(pay + dlen, pd->cr3, sva2, 4) != 0)
                        return (uint64_t)(int64_t)(-LINUX_EFAULT);
                    return rax;
                }
                if (linux_user_copy_in(pay, pd->cr3, sva, n) != 0) {
                    /* The destination the child could not write (or an
                     * unmapped span): -EFAULT into rax, apply's value
                     * discarded — the task hears the truth about its own
                     * pointer. linux_user_copy_in wrote NOTHING on this
                     * path (validate-then-write), and rax is this
                     * refusal rather than the success the reply claimed
                     * for bytes that never landed. */
                    return (uint64_t)(int64_t)(-LINUX_EFAULT);
                }
                /* E7 increment 34: this shape is a 14 that carried its
                 * oldset back, so the kernel's copy of the mask follows the
                 * call it just answered — on a consent only. The stage is
                 * consumed either way: a refusal (rax != 0) leaves the copy
                 * where it was, and a stale stage must never answer a later
                 * 14. */
                if (expect_num == LINUX_RT_SIGPROCMASK && pd &&
                    pd->linux_sig_mask_stage_valid) {
                    uint64_t nm = pd->linux_sig_mask_stage_new;
                    pd->linux_sig_mask_stage_valid = 0;
                    pd->linux_sig_mask_stage_probe = 0;
                    pd->linux_sig_mask_stage_old   = 0;
                    pd->linux_sig_mask_stage_new   = 0;
                    pd->linux_sig_mask_stage_dst   = 0;
                    if (rax == 0) pd->linux_sig_mask = nm;
                }
                return rax;
            }
        }

        /* CAP_ERR_STATE with no CLOSE is "queue drained": a spurious wake
         * (wake-all over-hits, or a close consumed earlier). Everything
         * else — EBADF / TYPE / BUFSZ (a reply with attached caps or an
         * oversized payload never fits the no-loss rule) — is the channel
         * answering wrongly for this task, mapped like any reply status. */
        if (rr != CAP_ERR_STATE)
            return (uint64_t)(int64_t)linux_errno_from_cap(rr);

        if (!cap_wait_chans(&chan_id, 1, (void*)(uintptr_t)expect_num,
                            SYS_LINUX_TRAP_RESUME, 0))
            return (uint64_t)(int64_t)linux_errno_from_cap(CAP_EAGAIN);
    }
}
