#!/usr/bin/env bash
# tests/env_catalog_live_check.sh — §9.1's mediated catalog, exercised for
# real: on a RUNNING cluster, define a partition, seed its namespace with an
# object (and one object deliberately outside it), create an environment in
# that partition, and then drive `catalog info | list | stat | read` INTO that
# environment through `env attach` — requiring every answer to come back on
# the environment's own console — and then the fifth verb, `catalog sql`,
# whose read-only promise (§9.1's first cut) is asserted where it can only
# be asserted: live, with a real row-set table behind it — and then the sixth
# verb, `catalog install`, the ONE write, whose row must come back stamped
# with the environment's own partition and then be readable through the
# surface that just declared it.
#
# ─── Why this exists ───────────────────────────────────────────────────────
# tests/env_catalog_broker_check.sh proves the §9.1 wiring from the SOURCE:
# the service is linked, the CAP exclusion is present, the manifest carries
# the fifth cap, the client chain reaches the applet. Its own header is
# explicit that these are source guards, and the roadmap named the missing
# half: "an environment that has never been booted has never made a CAT_INFO
# call". Every link in that chain is a place where the build can be right and
# the running system still wrong — a cap that resolves but is registered
# under the wrong partition, an applet that is registered but never reached
# from a console line, a reply that is sent but never drains back out. None
# of those is visible from source, and all of them fail as SILENCE: the
# tenant types `catalog info` and hears nothing. This is the guard that would
# notice.
#
# ─── What it asserts, and why each needs a running system ──────────────────
#   1. A leader answers /api/health — the control plane this guard drives is
#      live, not a stale port that still accepts a connection.
#   2. The namespace is seeded on BOTH sides of the boundary, and the foreign
#      half is proved foreign by a view the environment cannot see:
#        · `POST /api/partition/assign` puts the bearer uid in the new
#          partition, so `journal create` (owner = that uid, hence
#          partition_get_for_uid()) lands an object IN it, and `insert` puts
#          a record field on it for CAT_READ to find;
#        · `POST /api/valloc` hardcodes owner_uid 0, so it lands in
#          PARTITION_SYSTEM — a second object in the SAME catalog, outside
#          this namespace. GET /api/objects names it, which is what makes a
#          later NOENT a boundary answer rather than a missing object.
#   3. `env create` / `env list` / `env attach` reach the environment (E6's
#      surface, re-asserted because everything below depends on it): the
#      listing's env_id equals the create's, and the attach carries the
#      environment's own `[env-id] index=1 pid=…` with the pid the listing
#      reported. Without that tie, "the answer came back" could mean any
#      console in the partition.
#   4. `catalog info` through attach names THIS partition. The line is the
#      kernel's own answer (env_catalog.c's CAT_INFO reply), so a tenant can
#      verify the boundary the filtering is computed from instead of
#      trusting it. A client with no channel, or a channel registered under
#      another partition, fails here.
#   5. `catalog list 0 8` carries the in-partition object and NOT the foreign
#      one, with the header echoing the same partition id and count <= total
#      — the boundary, seen from inside.
#   6. `catalog list 99 8` comes back empty with `(empty page)`: the skip is
#      page*page_size arithmetic in the KERNEL, so a pager that ignored `skip`
#      would hand page 99 the objects page 0 had.
#   7. `catalog stat <in>` returns real metadata (type/tier/pages/owner/
#      database), and `catalog stat <out>` returns the SERVICE'S OWN refusal
#      line — "CAT_STAT refused by kernel.env.catalog — not served by the §9
#      mediated surface" — with no data after it. §9.1's contract is that a
#      refusal reaches the caller's transcript rather than silence, and this
#      transcript is the environment's console.
#   8. `catalog read <in> <key>` returns the exact value `insert` wrote; a
#      key that does not exist returns CAT_READ's refusal. The needle is the
#      VALUE, which never appears in the line this guard types, so an echoed
#      command could not satisfy it.
#  9. `catalog install NAME PAGES` — CAT_APP_INSTALL, the one write verb:
#        · the reply names THIS partition and the channel's owner uid, both
#          read from the process descriptor the cap was created with — a
#          tenant that states neither authority field receives its own
#          namespace back, and the row is then visible to list and stat;
#        · a second install of the same name is refused BY NAME (EXIST), so
#          this arm cannot shadow a program the loader resolves globally;
#        · a zero-page install never reaches the service — it is a usage
#          error at the caller and nothing is declared.
#      What this surface CANNOT reach is said with the arm itself: the applet
#      always sends type PROGRAM, so CAT_ERR_TYPE is a host-test gate, and the
#      shape refusals are the client's own (tests/env_catalog_host_test.c §12c
#      and catalog_client.rs's unit tests).
#  10. The row is NOT only in memory: after this node resets itself
#      (`POST /api/node/reboot`, no checkpoint taken), the boot's
#      `[PERSIST] Catalog restored` line proves the snapshot was read back,
#      `catalog stat` in a fresh environment reports the same metadata, and a
#      second `catalog install` of the name is still refused EXIST — the
#      kernel answers the write verb after a reboot, and the row it refuses
#      for is the one this file declared before it. This arm sits between the
#      install and the SQL seed, so the install is the LAST catalog writer
#      before the reset: no later write can carry the row for it. What that
#      does NOT show: a power cut (this is a clean in-place reset on the same
#      NVMe image), and nothing about the app's image, which install does not
#      carry.
#  11. `catalog sql` — the SQL path (CAT_QUERY), read-only end to end, seeded
#      and read on the environment the reboot left behind:
#        · a real row-store table is seeded the documented three-step way
#          (valloc -> schema set -> table create) under the bearer uid,
#          which lands it IN this partition, and INSERT puts a run-unique
#          value on it;
#        · `catalog sql SELECT * FROM <tbl>` through attach returns a page
#          whose head counts that one row and whose cell carries the value
#          only the INSERT wrote — the engine ran, the boundary held, and
#          the reply's byte length matched its own head (the cursor's g.off);
#        · `catalog sql DROP TABLE <tbl>` is refused BY NAME with
#          "only SELECT is served on this surface", and the row is STILL
#          there afterwards — a refusal that executed would be the one bug
#          this arm exists to catch, since deny-then-execute looks exactly
#          like deny from a transcript that only shows the refusal;
#        · `catalog sql SELECT * FROM <foreign>` is answered NOENT, not PERM
#          and not rows — the partition boundary, enforced on a name the
#          SQL path resolved for itself rather than one this file typed
#          into a CAT_LIST.
#
# Teeth: every assertion reads the answer out of the ENVIRONMENT's console.
# A guard that never sent a verb, sent it to the node's own shell instead, or
# matched its own command line fails. The needles are text only the kernel's
# service (or its client) can compose, never text this file writes.
#
# Prerequisite: a running cluster (./run-cluster.sh --nodes 3), curl, python3
# and AEROSLS_TOKEN — the /api routes sit behind the bearer-token gate.
#
# GUARD-KIND: runtime (needs a live cluster, never a build). Without one,
# NOTHING here runs — not the five read verbs and not CAT_APP_INSTALL — so a
# successful build is never evidence for any clause in this file. The offline
# half is tests/env_catalog_broker_check.sh (clause Q5 for the install arm).
#
# Exit: 0 if every assertion held, 1 if one failed, 2 on a missing
# prerequisite (no cluster, no token, no python3, no leader). On exit 2 the
# message says outright that no clause was checked.
set -u
cd "$(dirname "$0")/.."   # repo root

HTTP_BASE="${AEROSLS_HTTP_BASE:-3000}"
TOKEN="${AEROSLS_TOKEN:-}"
CLUSTER_DIR="${AEROSLS_CLUSTER_DIR:-cluster}"
PID_FILE="$CLUSTER_DIR/cluster.pids"

# Unique per run: the partition, both object names and the record value come
# from this shell's pid, so a crashed run can never make the next one fail
# with "already exists" or pass on a row the last one left behind.
RUN=$$
PART_NAME="e91cat-$RUN"
IN_OBJ="e91cat_in_$RUN"
OUT_OBJ="e91cat_out_$RUN"
REC_KEY="k1"
REC_VALUE="e91val-$RUN"

POLL=1
WAIT_CLUSTER=180     # election on a 3-node TCG cluster, the same generosity
                     # the other runtime guards give it
WAIT_ENVLIST=60      # the environment's console registering (E6's window)
WAIT_VERB=30         # one verb's answer draining back through env attach
WAIT_TEARDOWN=30     # the environment leaving the listing, best-effort
WAIT_REBOOT=300     # POST /api/node/reboot -> booted, formed, answering again

# A missing prerequisite is not a pass. Say that no clause ran, so a build
# that is green is never read as coverage of a guard that never started.
prereq_fail() {   # $1 = reason
    echo "ABORT: $1" >&2
    echo "       No clause was checked: every arm in this file, CAT_APP_INSTALL" >&2
    echo "       included, drives a LIVE cluster through env attach. For the source" >&2
    echo "       half, run tests/env_catalog_broker_check.sh (clause Q5)." >&2
    exit 2
}

command -v curl    >/dev/null 2>&1 || prereq_fail "curl not found."
command -v python3 >/dev/null 2>&1 || prereq_fail "python3 not found (JSON parsing)."
[ -f "$PID_FILE" ] || prereq_fail "no $PID_FILE -- is a cluster running? Start one first: ./run-cluster.sh --nodes 3"
[ -n "$TOKEN" ] || prereq_fail "AEROSLS_TOKEN is unset -- /api routes sit behind the bearer token gate. Export AEROSLS_TOKEN=<token> and re-run."

NODE_IDS="$(awk '{print $1}' "$PID_FILE")"
[ -n "$NODE_IDS" ] || prereq_fail "$PID_FILE is empty -- nothing to test."

CURL_EXTRA=(-H "Authorization: Bearer $TOKEN")
fail=0
L_PORT=""
NODE=""
ENV_ID=""
ENV_ID1=""       # the pre-reboot environment, kept so teardown sweeps both
PART_ID=""
OUT_OBJ_CREATED=""
VERB_OUT=""
TEARDONE=0

# ─── transport ────────────────────────────────────────────────────────────
# A down QEMU hostfwd port accepts the TCP connect and then times out, so
# every probe is bounded. GET_STATUS/POST_STATUS carry the HTTP code for the
# caller's own diagnostics; nothing here retries a mutation, because a
# mutation that never reached the node must be visible, not applied twice.
GET_STATUS=""; GET_BODY=""
get() {   # $1 = path
    local out
    out="$(curl -s --max-time 15 -w '\n%{http_code}' "${CURL_EXTRA[@]}" \
                "http://127.0.0.1:$L_PORT$1" 2>/dev/null)"
    GET_STATUS="$(printf '%s' "$out" | tail -n1)"
    GET_BODY="$(printf '%s' "$out" | sed '$d')"
}

POST_STATUS=""; POST_BODY=""
post() {  # $1 = path, $2 = JSON body
    local out
    out="$(curl -s --max-time 15 -w '\n%{http_code}' "${CURL_EXTRA[@]}" \
                -H 'Content-Type: application/json' -d "$2" \
                "http://127.0.0.1:$L_PORT$1" 2>/dev/null)"
    POST_STATUS="$(printf '%s' "$out" | tail -n1)"
    POST_BODY="$(printf '%s' "$out" | sed '$d')"
}

jget() {  # $1 = json, $2 = field -> value or empty
    python3 - "$1" "$2" <<'PY'
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    d = {}
v = d.get(sys.argv[2])
if v is None:   print("")
elif v is True: print("true")
elif v is False:print("false")
else:           print(v)
PY
}

# ─── hard failure: name it, show what the verb returned, let the trap tear
# the run down (env + partition + the foreign object) on the way out ────────
report_and_exit() {
    echo "FAIL  the §9.1 live catalog surface (env create + attach + six verbs)" >&2
    echo "      partition='${PART_ID:-none}' env='${ENV_ID:-none}' node='${NODE:-none}'" >&2
    if [ -n "$VERB_OUT" ]; then
        echo "      last verb output:" >&2
        printf '%s\n' "$VERB_OUT" | tail -25 | sed 's/^/        /' >&2
    fi
    if [ -n "$NODE" ]; then
        echo "      kernel lines (env / catalog / partition):" >&2
        grep -a "\[ENV-CATALOG\]\|\[ENV\]\|\[PARTITION\]\|\[CATALOG\]" \
            "$CLUSTER_DIR/node$NODE.log" 2>/dev/null | tail -20 | sed 's/^/        /' >&2
    fi
    exit 1
}

die_fail() {   # $1 = message
    echo "FAILED: $1" >&2
    if [ -n "$VERB_OUT" ]; then
        printf '%s\n' "$VERB_OUT" | tail -20 | sed 's/^/        /' >&2
    fi
    fail=1
    report_and_exit
}

# ─── teardown (also the EXIT trap, so a failure mid-run leaves nothing) ───
# partition destroy kills the partition's processes and vfrees its objects,
# and clears the uid assignment made below; the foreign object lives in
# PARTITION_SYSTEM, so it needs its own vfree.
teardown() {
    [ "$TEARDONE" = 1 ] && return
    TEARDONE=1
    [ -n "$L_PORT" ] || return 0
    [ -n "$PART_ID" ] || return 0
    echo "==> teardown"
    # Two environments when the reboot arm ran: the pre-reset one (which the
    # reset already took) and the one made after it. Both are swept.
    local eid i
    for eid in ${ENV_ID1:-} ${ENV_ID:-}; do
        [ -n "$eid" ] || continue
        sh_exec "env destroy $PART_ID $eid" 2>/dev/null || true
        for i in $(seq 1 60); do
            sh_exec "env list $PART_ID" 2>/dev/null || true
            printf '%s' "$SHEL_OUT" | grep -Fq "env_id=$eid" || break
            sleep 0.5
        done
        if printf '%s' "$SHEL_OUT" | grep -Fq "env_id=$eid"; then
            echo "note: env $eid still listed after 30s (the live failover guard owns that assertion)"
        else
            echo "ok:   env $eid left the listing"
        fi
    done
    sh_exec "partition destroy $PART_ID" 2>/dev/null || true
    case "$SHEL_OUT" in
        *"[PARTITION] destroy $PART_ID -> OK"*|*"[PARTITION] partition $PART_ID destroyed"*)
            echo "ok:   partition $PART_ID destroyed (its objects and the uid assignment went with it)" ;;
        *)  echo "note: partition destroy answered: $(printf '%s' "$SHEL_OUT" | tail -2 | tr '\n' ' ')" ;;
    esac
    if [ -n "$OUT_OBJ_CREATED" ]; then
        sh_exec "vfree $OUT_OBJ" 2>/dev/null || true
        get /api/objects
        if printf '%s' "$GET_BODY" | grep -Fq -- "\"$OUT_OBJ\""; then
            echo "note: '$OUT_OBJ' is still in the global catalog after vfree"
        else
            echo "ok:   the foreign object '$OUT_OBJ' was removed"
        fi
    fi
}
trap 'rc=$?; teardown; exit $rc' EXIT
trap 'exit 130' INT TERM

# ─── the shell passthrough ────────────────────────────────────────────────
# POST /api/shell/exec runs the FULL sls_shell_execute() dispatch (the same
# one the serial console drives) and returns its captured output. SHEL_OUT /
# SHEL_RECOG are what every assertion reads: `recognized:false` means the node
# did not understand the command at all, which is a failure, never a pass.
SHEL_OUT=""; SHEL_RECOG=""
sh_exec() {   # $1 = command line
    local body
    body="$(python3 - "$1" <<'PY'
import json, sys
print(json.dumps({"command": sys.argv[1]}))
PY
)"
    post /api/shell/exec "$body"
    SHEL_RECOG="$(jget "$POST_BODY" recognized)"
    SHEL_OUT="$(python3 - "$POST_BODY" <<'PY' 2>/dev/null
import json, sys
try:
    d = json.loads(sys.argv[1])
except Exception:
    sys.exit(0)
sys.stdout.write(d.get("output") or "")
PY
)"
    SHEL_OUT="$(printf '%s' "$SHEL_OUT" | tr -d '\r')"
    [ "$SHEL_RECOG" = "false" ] && return 1
    return 0
}

# ─── env attach: send a line, drain the answer ────────────────────────────
# `env attach <partition> <env> <line>` writes into the environment's OWN
# console (the kernel appends the terminator — env_console.c: a line needs
# its terminator or the sh applet never completes the command); a bare
# `env attach …` drains what the environment produced. env_console_write
# refuses a line while the peer still holds the previous one (the kernel's
# flow control), so the send retries exactly as
# tests/env_shell_surface_check.sh's console_send does.
ATTACH_OUT=""
attach_drain() {
    sh_exec "env attach $PART_ID $ENV_ID" || true
    ATTACH_OUT="$ATTACH_OUT$SHEL_OUT"
}

attach_send() {   # $1 = the line
    local t
    for t in $(seq 1 20); do
        sh_exec "env attach $PART_ID $ENV_ID $1" || true
        case "$SHEL_OUT" in
            *"no such environment console"*)
                die_fail "env attach could not reach the environment console for '$1'" ;;
            *"input refused"*|*"queued 0 byte"*)
                sleep 1; continue ;;
            *"queued "*byte*)
                return 0 ;;
        esac
        sleep 1
    done
    die_fail "the environment never accepted '$1' through env attach (20s of refusals; last output: $SHEL_OUT)"
}

# run_verb <line> <needle> — send, then poll the drain until the needle has
# arrived AFTER the send. Everything already accumulated is stripped first,
# so an answer an earlier verb left behind cannot satisfy this one.
run_verb() {
    local before i got
    VERB_OUT=""
    attach_drain
    before="$ATTACH_OUT"
    attach_send "$1"
    for i in $(seq 1 $((WAIT_VERB * 2))); do
        attach_drain
        got="${ATTACH_OUT#"$before"}"
        if printf '%s' "$got" | grep -Fq -- "$2"; then
            VERB_OUT="$got"
            return 0
        fi
        sleep 0.5
    done
    VERB_OUT="${ATTACH_OUT#"$before"}"
    return 1
}

# expect / reject — the two assertions, each printing what it saw. Both only
# set `fail`; the run continues so one guard reports every verb at once.
expect() {   # $1 = needle, $2 = what it proves
    if printf '%s' "$VERB_OUT" | grep -Fq -- "$1"; then
        echo "ok:   $2"
    else
        echo "FAILED: $2 — expected '$1' in the environment's console output:" >&2
        printf '%s\n' "${VERB_OUT:-<nothing>}" | tail -20 | sed 's/^/        /' >&2
        fail=1
    fi
}

reject() {   # $1 = needle, $2 = what its absence proves
    if printf '%s' "$VERB_OUT" | grep -Fq -- "$1"; then
        echo "FAILED: $2 — '$1' must not appear, but it did:" >&2
        printf '%s\n' "$VERB_OUT" | tail -20 | sed 's/^/        /' >&2
        fail=1
    else
        echo "ok:   $2"
    fi
}

# ─── 1. the cluster must exist, and elect ─────────────────────────────────
echo "==> waiting for the cluster to form (up to ${WAIT_CLUSTER}s)"
deadline=$(( $(date +%s) + WAIT_CLUSTER ))
leader=""; up=""
n_nodes="$(printf '%s\n' $NODE_IDS | wc -l)"
while :; do
    up=""; leader=""
    for id in $NODE_IDS; do
        L_PORT=$((HTTP_BASE + id))   # get() talks to THIS node while we look
        get /api/cluster || continue
        [ "$GET_STATUS" = "200" ] || continue
        up="$up $id"
        role="$(jget "$GET_BODY" role)"
        active="$(jget "$GET_BODY" active_nodes)"
        if [ -z "$leader" ] && [ "$role" = "LEADER" ]; then
            if [ "$n_nodes" -lt 2 ] || [ "${active:-0}" -ge 2 ] 2>/dev/null; then
                leader="$id"
            fi
        fi
    done
    [ -n "$leader" ] && break
    [ "$(date +%s)" -ge "$deadline" ] && break
    sleep "$POLL"
done
if [ -z "$leader" ]; then
    prereq_fail "no leader emerged within ${WAIT_CLUSTER}s; nodes that answered:${up:- none}. Election needs a quorum -- ./run-cluster.sh --nodes 3"
fi
NODE="$leader"
L_PORT=$((HTTP_BASE + NODE))
echo "   node $NODE answering on port $L_PORT"

get /api/health
if [ "$GET_STATUS" = "200" ] && [ "$(jget "$GET_BODY" status)" = "ok" ]; then
    echo "ok:   /api/health answers a live kernel body on node $NODE"
else
    echo "ABORT: /api/health did not answer a live body (HTTP $GET_STATUS: $GET_BODY)" >&2
    exit 2
fi

# ─── 2. a partition, then a namespace on both sides of its boundary ───────
post /api/partitions "{\"name\":\"$PART_NAME\"}"
PART_ID="$(jget "$POST_BODY" partition_id)"
if [ "$POST_STATUS" = "200" ] && [ "$(jget "$POST_BODY" ok)" = "true" ] \
   && [ -n "$PART_ID" ] && [ "$PART_ID" != "0" ] && [ "$PART_ID" != "4294967295" ]; then
    echo "ok:   POST /api/partitions defined '$PART_NAME' as partition $PART_ID"
else
    echo "ABORT: could not define partition '$PART_NAME' (HTTP $POST_STATUS: $POST_BODY)" >&2
    exit 2
fi

# The bearer token's own uid: `journal create` stamps owner_uid from the
# shell session, which api_shell_exec_post() reseeds from that token on every
# call. Assigning it to the partition is what makes the seeded object land
# INSIDE the namespace (partition_get_for_uid); the partition destroy in the
# teardown clears the assignment again.
get /api/session/whoami
SEED_UID="$(jget "$GET_BODY" uid)"
if [ -z "$SEED_UID" ]; then
    echo "ABORT: /api/session/whoami did not name a uid (HTTP $GET_STATUS: $GET_BODY)" >&2
    exit 2
fi
post /api/partition/assign "{\"uid\":$SEED_UID,\"partition_id\":$PART_ID}"
if [ "$POST_STATUS" = "200" ] && [ "$(jget "$POST_BODY" ok)" = "true" ]; then
    echo "ok:   uid $SEED_UID assigned to partition $PART_ID (the seeded object's owner resolves here)"
else
    echo "ABORT: could not assign uid $SEED_UID to partition $PART_ID (HTTP $POST_STATUS: $POST_BODY)" >&2
    exit 2
fi

# The foreign object: POST /api/valloc hardcodes owner_uid 0, so it resolves
# to PARTITION_SYSTEM whatever else has been assigned. GET /api/objects
# filters by no partition, so it is the independent proof the object exists.
post /api/valloc "{\"name\":\"$OUT_OBJ\",\"type\":1,\"pages\":1}"
OUT_OBJ_CREATED="$(jget "$POST_BODY" ok)"
get /api/objects
if [ "$OUT_OBJ_CREATED" = "true" ] && printf '%s' "$GET_BODY" | grep -Fq -- "\"$OUT_OBJ\""; then
    echo "ok:   the foreign object '$OUT_OBJ' exists in the global catalog (GET /api/objects names it)"
else
    echo "FAILED: the foreign object '$OUT_OBJ' was not created (valloc ok='$OUT_OBJ_CREATED'); without it, a later NOENT proves nothing" >&2
    echo "        POST /api/valloc said: $POST_BODY" >&2
    fail=1
fi

# The in-partition object, and a record field for CAT_READ to find.
sh_exec "journal create $IN_OBJ" \
    || die_fail "'journal create $IN_OBJ' was not recognised by the node shell"
sh_exec "insert $IN_OBJ $REC_KEY $REC_VALUE" \
    || die_fail "'insert $IN_OBJ $REC_KEY …' was not recognised by the node shell"
echo "ok:   namespace seeded: '$IN_OBJ'.$REC_KEY inside partition $PART_ID, '$OUT_OBJ' outside it"

# ─── 3. the environment, reached the way E6 proved it can be ──────────────
post "/api/partition/$PART_ID/env" '{"index":1}'
ENV_ID="$(jget "$POST_BODY" env_id)"
if [ "$POST_STATUS" = "200" ] && [ "$(jget "$POST_BODY" ok)" = "true" ] \
   && [ -n "$ENV_ID" ] && [ "$ENV_ID" != "0" ] \
   && [ "$(jget "$POST_BODY" partition)" = "$PART_ID" ]; then
    echo "ok:   POST /api/partition/$PART_ID/env created env $ENV_ID in partition $PART_ID"
else
    echo "FAILED: no environment in partition $PART_ID (HTTP $POST_STATUS: $POST_BODY)" >&2
    fail=1
    report_and_exit
fi

# The listing and the announcement, tied together: without this, "the answer
# came back" could be any console in the partition.
LIST_ROW=""; PX_PID=""
for i in $(seq 1 $((WAIT_ENVLIST * 2))); do
    sh_exec "env list $PART_ID" || true
    LIST_ROW="$(printf '%s' "$SHEL_OUT" | grep -F "[ENV] env partition=$PART_ID env_id=$ENV_ID " | head -1)"
    [ -n "$LIST_ROW" ] && break
    sleep 0.5
done
if [ -z "$LIST_ROW" ]; then
    die_fail "\`env list $PART_ID\` never reported env $ENV_ID (last output: ${SHEL_OUT:-<none>})"
fi
PX_PID="$(printf '%s' "$LIST_ROW" | grep -o 'posix_pid=[0-9]*' | cut -d= -f2)"
if [ -z "$PX_PID" ] || [ "$PX_PID" = "0" ]; then
    die_fail "the listing row carried no usable posix_pid (row: $LIST_ROW)"
fi
echo "ok:   \`env list $PART_ID\` reports env $ENV_ID with posix_pid=$PX_PID"

announce=""
for i in $(seq 1 $((WAIT_ENVLIST * 2))); do
    attach_drain
    announce="$(printf '%s' "$ATTACH_OUT" | grep -o '\[env-id\] index=[0-9]* pid=[0-9]*' | head -1)"
    [ -n "$announce" ] && break
    sleep 0.5
done
if [ -n "$announce" ] && [ "$announce" = "[env-id] index=1 pid=$PX_PID" ]; then
    echo "ok:   \`env attach $PART_ID $ENV_ID\` carries the environment's own announcement ('$announce')"
else
    die_fail "the console the shell attached to does not state this environment's identity (expected '[env-id] index=1 pid=$PX_PID', got '${announce:-nothing}')"
fi

# ─── 4. CAT_INFO — the kernel's own answer for THIS channel ───────────────
if run_verb "catalog info" "the kernel's own answer for this channel"; then
    expect "partition $PART_ID " "CAT_INFO names partition $PART_ID — the channel registered under the environment's own partition"
    expect "objects "           "CAT_INFO carries the service's real ceilings"
    reject "no catalog channel" "the environment's manifest named the catalog cap (ctx.catalog() was Some)"
else
    die_fail "\`catalog info\` through \`env attach\` never answered — nothing came back on the environment's console in ${WAIT_VERB}s"
fi

# ─── 5. CAT_LIST — the namespace, with the boundary visible ───────────────
if run_verb "catalog list 0 8" "objects (partition $PART_ID)"; then
    head_line="$(printf '%s' "$VERB_OUT" | grep -Eo "page 0: [0-9]+ of [0-9]+ objects \(partition $PART_ID\)" | head -1)"
    if [ -n "$head_line" ]; then
        echo "ok:   \`catalog list 0 8\` header is '$head_line'"
        cnt="$(printf '%s' "$head_line" | sed -n 's/^page 0: \([0-9]*\) of \([0-9]*\) objects.*/\1/p')"
        tot="$(printf '%s' "$head_line" | sed -n 's/^page 0: \([0-9]*\) of \([0-9]*\) objects.*/\2/p')"
        if [ -n "$cnt" ] && [ -n "$tot" ] && [ "$cnt" -le "$tot" ]; then
            echo "ok:   count $cnt <= total $tot — the page is a slice of the namespace it reports"
        else
            echo "FAILED: the list header reported count '$cnt' against total '$tot'" >&2
            fail=1
        fi
    else
        echo "FAILED: the list header did not report this partition's page (expected 'page 0: N of T objects (partition $PART_ID)')" >&2
        printf '%s\n' "$VERB_OUT" | tail -20 | sed 's/^/        /' >&2
        fail=1
    fi
    expect "  $IN_OBJ"  "the in-partition object is in the page"
    reject "  $OUT_OBJ" "the foreign object is NOT in the page (the boundary holds from inside)"
else
    die_fail "\`catalog list 0 8\` never answered through env attach in ${WAIT_VERB}s"
fi

# The pager's own arithmetic, in the kernel: page 99 is past every object
# this partition holds, and only an honest skip lands on empty.
if run_verb "catalog list 99 8" "objects (partition $PART_ID)"; then
    if printf '%s' "$VERB_OUT" | grep -Eq "page 99: 0 of [0-9]+ objects \(partition $PART_ID\)"; then
        echo "ok:   \`catalog list 99 8\` is empty (page 99: 0 of T) — the kernel skips by page*page_size"
    else
        echo "FAILED: page 99 was not empty — the pager did not skip to the end:" >&2
        printf '%s\n' "$VERB_OUT" | tail -20 | sed 's/^/        /' >&2
        fail=1
    fi
    expect "(empty page)" "the service says so in words, rather than returning a plausible page"
else
    die_fail "\`catalog list 99 8\` never answered through env attach in ${WAIT_VERB}s"
fi

# ─── 6. CAT_STAT — real metadata inside, a named refusal outside ──────────
if run_verb "catalog stat $IN_OBJ" "owner="; then
    if printf '%s' "$VERB_OUT" | grep -Eq "type=[0-9]+ tier=[0-9]+ pages=1 owner=[0-9]+ database=[0-9]+"; then
        echo "ok:   \`catalog stat $IN_OBJ\` returns the real metadata ($(printf '%s' "$VERB_OUT" | grep -Eo 'type=[0-9]+ tier=[0-9]+ pages=[0-9]+ owner=[0-9]+ database=[0-9]+' | head -1))"
    else
        echo "FAILED: CAT_STAT's answer was not this object's metadata:" >&2
        printf '%s\n' "$VERB_OUT" | tail -20 | sed 's/^/        /' >&2
        fail=1
    fi
else
    die_fail "\`catalog stat $IN_OBJ\` never answered through env attach in ${WAIT_VERB}s"
fi

if run_verb "catalog stat $OUT_OBJ" "refused by kernel.env.catalog"; then
    expect "CAT_STAT refused" "the foreign name comes back as the service's OWN refusal, visible in this transcript"
    reject "type="            "…and with no data — a refusal is not a shaped answer"
else
    die_fail "\`catalog stat $OUT_OBJ\` produced no refusal line in ${WAIT_VERB}s — a name outside the namespace must be answered by name, not left silent"
fi

# ─── 7. CAT_READ — the value that was written, and the key that was not ──
# The needle is the VALUE, which never appears in the line this guard typed
# into `catalog read`, so an echoed command line cannot satisfy it.
if run_verb "catalog read $IN_OBJ $REC_KEY" "$REC_VALUE"; then
    expect "$REC_VALUE" "CAT_READ returns the record field \`insert\` wrote, byte for byte"
else
    die_fail "\`catalog read $IN_OBJ $REC_KEY\` never returned '$REC_VALUE' in ${WAIT_VERB}s"
fi

if run_verb "catalog read $IN_OBJ nokey" "refused by kernel.env.catalog"; then
    expect "CAT_READ refused" "a key that does not exist is refused by name rather than answered with an empty value"
else
    die_fail "\`catalog read $IN_OBJ nokey\` produced no refusal line in ${WAIT_VERB}s"
fi

# ─── 8. CAT_APP_INSTALL — the one write verb, and the stamp it cannot fake ─
# The verb this file never covered: five reads, then a write. What can be
# asserted live is the kernel's OWN stamp, which is why no needle below is a
# line this file typed: the partition and the owner uid come off the process
# descriptor cap_create_sidecar() registered the channel with, so a tenant
# that asks for no authority receives its own namespace back.
#
# The reach limits are stated here rather than implied: `catalog install`
# always sends type PROGRAM (so CAT_ERR_TYPE is unreachable from this
# surface), and the shape refusals are local to the applet and the client.
# The host test proves those gates; this arm proves the path a tenant walks.
APP="e91app_$RUN"
APP_PAGES=2
APP_TYPE=7          # CAT_OBJ_TYPE_PROGRAM — the only type an install makes

if run_verb "catalog install $APP $APP_PAGES" "installed $APP:"; then
    app_line="$(printf '%s' "$VERB_OUT" | grep -F "installed $APP:" | head -1)"
    if printf '%s' "$app_line" | grep -Fq "PROGRAM in partition $PART_ID (stamped from this channel)"; then
        echo "ok:   CAT_APP_INSTALL declared '$APP' in partition $PART_ID — the descriptor's stamp, never the wire's"
    else
        echo "FAILED: the install answered with another partition, or none: '$app_line'" >&2
        fail=1
    fi
    APP_OWNER="$(printf '%s' "$app_line" | sed -n 's/.*owner uid \([0-9][0-9]*\),.*/\1/p')"
    APP_TIER="$(printf '%s' "$app_line" | sed -n 's/.*tier \([0-9][0-9]*\)$/\1/p')"
    if [ -n "$APP_OWNER" ] && printf '%s' "$app_line" | grep -Fq ", $APP_PAGES page(s), tier"; then
        echo "ok:   the reply carries the channel's owner uid $APP_OWNER and the requested $APP_PAGES page(s)"
    else
        echo "FAILED: the install reply did not carry an owner uid and the page count: '$app_line'" >&2
        fail=1
    fi
    expect "object id 0x" "the kernel stamped an object id on the declared row"
    expect "no image, no capability" "the reply says what the row is NOT — a declaration, not a running app"
else
    die_fail "\`catalog install $APP $APP_PAGES\` never answered through env attach in ${WAIT_VERB}s — the one write verb is unreachable from this environment's console (last output: ${VERB_OUT:-<nothing>})"
fi

# The row is in THIS namespace: the list the tenant already reads names it,
# with the PROGRAM type the kernel chose rather than the type the wire named.
if run_verb "catalog list 0 8" "objects (partition $PART_ID)"; then
    if printf '%s' "$VERB_OUT" | grep -Eq "  $APP +type=$APP_TYPE tier=$APP_TIER"; then
        echo "ok:   \`catalog list 0 8\` carries '$APP' as type=$APP_TYPE (PROGRAM) tier=$APP_TIER — declared inside this partition"
    else
        echo "FAILED: the installed row is not in this partition's page as a PROGRAM:" >&2
        printf '%s\n' "$VERB_OUT" | tail -20 | sed 's/^/        /' >&2
        fail=1
    fi
else
    die_fail "\`catalog list 0 8\` did not answer after the install in ${WAIT_VERB}s"
fi

# stat ties the stamp to the metadata a TENANT can read back: the owner uid
# and the page count in the reply must be the ones the catalog reports.
if run_verb "catalog stat $APP" "type="; then
    if [ -n "$APP_OWNER" ] && printf '%s' "$VERB_OUT" | grep -Fq "type=$APP_TYPE tier=$APP_TIER pages=$APP_PAGES owner=$APP_OWNER "; then
        echo "ok:   \`catalog stat $APP\` reports type=$APP_TYPE tier=$APP_TIER pages=$APP_PAGES owner=$APP_OWNER — the reply and the row agree"
    else
        echo "FAILED: CAT_STAT's metadata for '$APP' does not match the install reply (owner='${APP_OWNER:-?}'):" >&2
        printf '%s\n' "$VERB_OUT" | tail -20 | sed 's/^/        /' >&2
        fail=1
    fi
    reject "refused" "the row this surface declared is served, not refused"
else
    die_fail "\`catalog stat $APP\` never answered in ${WAIT_VERB}s — the install replied but left no row"
fi

# A second install of the same name: EXIST, refused BY NAME, because the
# loader resolves a program name globally and a second entry would shadow.
if run_verb "catalog install $APP $APP_PAGES" "CAT_APP_INSTALL refused by kernel.env.catalog"; then
    expect "the name already exists somewhere in the catalog" "a duplicate name is refused BY NAME (EXIST) — no shadowing entry"
    reject "installed $APP:" "…and nothing was declared the second time"
else
    die_fail "\`catalog install $APP\` a second time was not refused in ${WAIT_VERB}s — the unique-name gate is not live"
fi

# A zero-page install is the caller's own usage error (exit 2), never a
# request the service answers: the kernel would give CAT_ERR_SHAPE.
if run_verb "catalog install $APP 0" "pages must be at least 1"; then
    expect "catalog: pages must be at least 1" "a zero-page install is refused at the caller as a usage error"
    reject "installed $APP:" "…and the service was never asked, so nothing was declared"
else
    die_fail "\`catalog install $APP 0\` gave no usage refusal in ${WAIT_VERB}s"
fi

# The kernel's own serial line, written INSIDE the install arm before the
# reply is sent. The console text could in principle be composed by the
# client; this line cannot — its absence means the kernel arm never ran.
KLOG="$CLUSTER_DIR/node$NODE.log"
app_logged=0
for i in $(seq 1 20); do
    if grep -aFq "app install '$APP' -> PROGRAM in partition $PART_ID (stamped from the descriptor)" "$KLOG" 2>/dev/null; then
        app_logged=1; break
    fi
    sleep 0.5
done
if [ "$app_logged" = 1 ]; then
    echo "ok:   node $NODE's log carries the kernel's own install line for '$APP' (the arm ran, not just the client)"
else
    echo "FAILED: $KLOG has no '[ENV-CATALOG] … app install '$APP' …' line — the console answer did not come from the kernel arm:" >&2
    grep -a "\[ENV-CATALOG\]" "$KLOG" 2>/dev/null | tail -10 | sed 's/^/        /' >&2
    fail=1
fi

# ─── 9. after this node reboots: the row is still there ──────────────────
# The install arm answers from object_catalog[], which is RAM. The claim
# that matters to a tenant is the one a reboot settles: `catalog install`
# still answers after the node restarts, and it answers EXIST for the name
# it declared before. That answer can only come from the catalog snapshot,
# because the reset in kernel/node_reset.c takes no checkpoint at all — so
# if the install arm did not persist (env_catalog.c step 7), this arm fails
# by name rather than quietly passing on a warm array.
#
# This arm runs DIRECTLY after the install and BEFORE the SQL seed (section
# 10), so the install is the last catalog writer before the reset: no later
# valloc, schema write or INSERT can snapshot the row on the install's
# behalf, and a removed persist_catalog() has no other writer to hide
# behind. That ordering is what the control measures: with step 7 deleted
# and the kernel rebuilt, this arm fails here; with the call back, it passes.
#
# The reset is in place, on the same NVMe image, with no power cut: this
# proves durability across a clean restart, not across lost writes.
ENV_ID1="$ENV_ID"
KLOG="$CLUSTER_DIR/node$NODE.log"
RB_MARK=$(wc -c < "$KLOG" 2>/dev/null || echo 0)
echo "==> restarting node $NODE to prove the installed row is not just memory"

# The route resets BEFORE the reply crosses the wire, so its HTTP status is
# not evidence; the kernel's own confirmed line is (api_node_reboot_post).
post /api/node/reboot '{"confirm":"reboot"}'
reset_seen=0
for i in $(seq 1 $((WAIT_REBOOT * 2))); do
    if tail -c +$((RB_MARK + 1)) "$KLOG" 2>/dev/null | grep -aq "POST /api/node/reboot confirmed"; then
        reset_seen=1; break
    fi
    sleep 0.5
done
if [ "$reset_seen" = 1 ]; then
    echo "ok:   node $NODE logged the confirmed reset (POST /api/node/reboot took)"
else
    die_fail "node $NODE never logged 'POST /api/node/reboot confirmed' in ${WAIT_REBOOT}s — nothing was rebooted, so nothing below was proved"
fi

# Back up, answering. A node that never returns must fail here, not at the
# first verb, so the report says which of the two went wrong.
back=0
for i in $(seq 1 $((WAIT_REBOOT * 2))); do
    get /api/health
    if [ "$GET_STATUS" = 200 ] && [ "$(jget "$GET_BODY" status)" = "ok" ]; then
        back=1; break
    fi
    sleep 0.5
done
if [ "$back" = 1 ]; then
    echo "ok:   node $NODE came back and answered /api/health again"
else
    die_fail "node $NODE did not answer /api/health within ${WAIT_REBOOT}s of its own reset — the cluster lost the node that holds this partition"
fi

# A partition create and an env create need the APIs to be up; a VERB needs
# a formed cluster. Same standard section 1 applies, re-asked here because
# the reboot moved the election.
quorum=""
deadline=$(( $(date +%s) + WAIT_REBOOT ))
while :; do
    for id in $NODE_IDS; do
        L_PORT=$((HTTP_BASE + id))
        get /api/cluster || continue
        [ "$GET_STATUS" = "200" ] || continue
        role="$(jget "$GET_BODY" role)"
        active="$(jget "$GET_BODY" active_nodes)"
        if [ "$role" = "LEADER" ] && [ "${active:-0}" -ge 2 ] 2>/dev/null; then
            quorum="$id"; break
        fi
    done
    [ -n "$quorum" ] && break
    [ "$(date +%s)" -ge "$deadline" ] && break
    sleep "$POLL"
done
L_PORT=$((HTTP_BASE + NODE))
if [ -n "$quorum" ]; then
    echo "ok:   the cluster re-formed after the reboot (node $quorum is LEADER with quorum)"
else
    die_fail "no leader with quorum within ${WAIT_REBOOT}s after node $NODE's reboot — the cluster never re-formed"
fi

# The catalog's own listing, read before any environment exists again: the
# row this file declared has to be in the restored snapshot, not just in
# the console history.
get /api/objects
if printf '%s' "$GET_BODY" | grep -Fq -- "\"name\":\"$APP\""; then
    echo "ok:   GET /api/objects still names '$APP' after the reboot (restored, not re-declared)"
else
    echo "FAILED: '$APP' is not in the catalog after the reboot — the install row was memory only:" >&2
    printf '%s\n' "$GET_BODY" | head -c 600 | sed 's/^/        /' >&2
    fail=1
    report_and_exit
fi

# The boot's own serial line: the snapshot was READ BACK. Without it the
# row above could only have come from something this boot did itself.
if tail -c +$((RB_MARK + 1)) "$KLOG" 2>/dev/null | grep -aq "\[PERSIST\] Catalog restored: [1-9]"; then
    echo "ok:   the boot logged '[PERSIST] Catalog restored: N entries' — the row came off NVMe"
else
    echo "FAILED: no '[PERSIST] Catalog restored' line after the reboot — the catalog snapshot was not read back:" >&2
    tail -c +$((RB_MARK + 1)) "$KLOG" 2>/dev/null | grep -a "\[PERSIST\]" | tail -10 | sed 's/^/        /' >&2
    fail=1
fi

# A fresh environment in the restored partition: the tenant's way back in.
post "/api/partition/$PART_ID/env" '{"index":2}'
ENV_ID="$(jget "$POST_BODY" env_id)"
if [ "$POST_STATUS" = "200" ] && [ "$(jget "$POST_BODY" ok)" = "true" ] \
   && [ -n "$ENV_ID" ] && [ "$ENV_ID" != "0" ] \
   && [ "$(jget "$POST_BODY" partition)" = "$PART_ID" ]; then
    echo "ok:   partition $PART_ID still exists after the reboot — POST /api/partition/$PART_ID/env created env $ENV_ID in it"
else
    echo "ABORT: could not create an environment in partition $PART_ID after the reboot (HTTP $POST_STATUS: $POST_BODY)" >&2
    exit 2
fi

LIST_ROW=""; PX_PID=""
for i in $(seq 1 $((WAIT_ENVLIST * 2))); do
    sh_exec "env list $PART_ID" || true
    LIST_ROW="$(printf '%s' "$SHEL_OUT" | grep -F "[ENV] env partition=$PART_ID env_id=$ENV_ID " | head -1)"
    [ -n "$LIST_ROW" ] && break
    sleep 0.5
done
PX_PID="$(printf '%s' "$LIST_ROW" | grep -o 'posix_pid=[0-9]*' | cut -d= -f2)"
if [ -z "$PX_PID" ] || [ "$PX_PID" = "0" ]; then
    die_fail "\`env list $PART_ID\` never reported env $ENV_ID after the reboot (last output: ${SHEL_OUT:-<none>})"
fi
announce=""
for i in $(seq 1 $((WAIT_ENVLIST * 2))); do
    attach_drain
    announce="$(printf '%s' "$ATTACH_OUT" | grep -o '\[env-id\] index=[0-9]* pid=[0-9]*' | tail -1)"
    [ -n "$announce" ] && break
    sleep 0.5
done
case "$announce" in
    *"pid=$PX_PID")
        echo "ok:   the new console announced '$announce' — this partition's environment, not another one" ;;
    *)
        die_fail "the post-reboot console did not announce env $ENV_ID's pid=$PX_PID (got '${announce:-nothing}')" ;;
    esac

# The row, read back the way a tenant reads it: same type, tier, pages and
# owner as the reply before the reset.
if run_verb "catalog stat $APP" "type="; then
    if [ -n "$APP_OWNER" ] && printf '%s' "$VERB_OUT" | grep -Fq "type=$APP_TYPE tier=$APP_TIER pages=$APP_PAGES owner=$APP_OWNER "; then
        echo "ok:   \`catalog stat $APP\` after the reboot reports type=$APP_TYPE tier=$APP_TIER pages=$APP_PAGES owner=$APP_OWNER — the same row"
    else
        echo "FAILED: the post-reboot metadata for '$APP' differs from the pre-reboot reply (owner='${APP_OWNER:-?}'):" >&2
        printf '%s\n' "$VERB_OUT" | tail -20 | sed 's/^/        /' >&2
        fail=1
    fi
    reject "refused" "the restored row is served, not refused"
else
    die_fail "\`catalog stat $APP\` never answered after the reboot in ${WAIT_VERB}s — the row did not survive"
fi

# And the write verb itself still answers: a second install is refused EXIST
# for the name declared before the reset. That refusal is the reboot-proof
# read of the row, and it is the only place the kernel re-checks uniqueness
# against restored entries.
if run_verb "catalog install $APP $APP_PAGES" "CAT_APP_INSTALL refused by kernel.env.catalog"; then
    expect "the name already exists somewhere in the catalog" "\`catalog install\` still answers after a reboot — the duplicate is refused EXIST against the restored row"
    reject "installed $APP:" "…and no second row was declared"
else
    die_fail "\`catalog install $APP\` after the reboot produced no answer in ${WAIT_VERB}s — the write verb does not survive a restart"
fi

# ─── 10. CAT_QUERY — a real row-store table read through the boundary ────────
# Seeded the way every other namespace above is seeded: through the node's
# shell under the bearer uid, so valloc's partition_get_for_uid() lands the
# object INSIDE this partition and the teardown's partition destroy takes it
# with everything else. The value is unique to this run, so a page holding
# a row some earlier run inserted cannot satisfy the needle.
TBL="e91tbl_$RUN"
QVAL="e91q-$RUN"

sh_exec "valloc $TBL 1 1" \
    || die_fail "'valloc $TBL' was not recognised by the node shell"
get /api/objects
if printf '%s' "$GET_BODY" | grep -Fq -- "\"$TBL\""; then
    echo "ok:   table object '$TBL' exists in the catalog (GET /api/objects names it)"
else
    die_fail "valloc never created '$TBL' — no table for CAT_QUERY to read (shell said: $(printf '%s' "$SHEL_OUT" | tail -2 | tr '\n' ' '))"
fi

sh_exec "schema set $TBL note STRING" \
    || die_fail "'schema set $TBL note STRING' was not recognised by the node shell"
sh_exec "table create $TBL" \
    || die_fail "'table create $TBL' was not recognised by the node shell"
case "$SHEL_OUT" in
    *"create '$TBL' -> OK"*)
        echo "ok:   \`table create $TBL\` promoted it to a row-set table (uses_rowstore — what CAT_QUERY requires)" ;;
    *)
        die_fail "'table create $TBL' did not promote the object (shell said: $(printf '%s' "$SHEL_OUT" | tail -3 | tr '\n' ' '))" ;;
esac

sh_exec "sql INSERT INTO $TBL (note) VALUES ('$QVAL')" \
    || die_fail "'sql INSERT INTO $TBL …' was not recognised by the node shell"
case "$SHEL_OUT" in
    *"[SQL] OK,"*)
        echo "ok:   the seed INSERT wrote one row carrying '$QVAL'" ;;
    *)
        die_fail "the seed INSERT never succeeded (shell said: $(printf '%s' "$SHEL_OUT" | tail -3 | tr '\n' ' ')) — nothing for CAT_QUERY to return" ;;
esac

# The page itself: the needle is the CELL VALUE, which never appears in the
# line this guard types — an echoed command or a plausible head cannot
# satisfy it — and the head is the service's own arithmetic over the real
# result set.
if run_verb "catalog sql SELECT * FROM $TBL" "$QVAL"; then
    expect "$QVAL" "CAT_QUERY returns the row the seed INSERT wrote, through the boundary, on this environment's console"
    expect "page 0: 1 row(s), 1 total" "the head reports exactly the one row the seed inserted (the cursor's own count)"
    expect "note" "the column names the service reported travel with the page"
    reject "refused" "the in-partition read is served, not refused"
else
    die_fail "\`catalog sql SELECT * FROM $TBL\` never returned '$QVAL' through env attach in ${WAIT_VERB}s — the SQL path is unreachable or the policy refused it (last output: ${VERB_OUT:-<nothing>})"
fi

# The read-only promise, live: DROP parses (it is a well-formed statement),
# then step 3 refuses it BY NAME. The row must still be there afterwards —
# a refusal that executed first would look identical in a transcript that
# only shows the refusal line.
if run_verb "catalog sql DROP TABLE $TBL" "CAT_QUERY refused by kernel.env.catalog"; then
    expect "only SELECT is served on this surface" "a DDL statement is refused BY NAME — the mediated surface admits SELECT alone"
    reject "row(s)" "…and with no page — a refusal is not a shaped answer"
else
    die_fail "\`catalog sql DROP TABLE $TBL\` produced no refusal line in ${WAIT_VERB}s — a non-SELECT reached the engine or was left silent"
fi

if run_verb "catalog sql SELECT * FROM $TBL" "$QVAL"; then
    expect "$QVAL" "the refused DROP never executed — the row is still there (deny-then-execute would have lost it)"
else
    die_fail "the table vanished after the refused DROP — execution happened behind a refusal (last output: ${VERB_OUT:-<nothing>})"
fi

# The boundary, on a name the SQL path resolved for itself: the foreign
# object exists in the SAME catalog but sits in PARTITION_SYSTEM, so
# cat_find() skips it and the answer is NOENT — not PERM (an existence
# oracle) and not rows (a boundary that leaked).
if run_verb "catalog sql SELECT * FROM $OUT_OBJ" "CAT_QUERY refused by kernel.env.catalog"; then
    reject "row(s)"             "no page — a foreign table yields nothing"
    reject "row-level policy denied" "the answer is absence (NOENT), not a PERM that names the object back"
    reject "$QVAL"               "certainly not this partition's data"
else
    die_fail "\`catalog sql SELECT * FROM $OUT_OBJ\` was not refused in ${WAIT_VERB}s — a foreign name was either served or left silent"
fi

# ─── 11. teardown (the EXIT trap runs it from here either way) ────────────
[ "$fail" -eq 0 ] || report_and_exit

echo "OK: §9.1's catalog surface answered end to end — a partition and an environment created in it, info/list/stat/read/sql and the one write verb (install) driven into that environment through \`env attach\`, every answer (all refusals included) on the environment's own console, and the installed row still there — and still refusing its name — after the node rebooted"
exit 0
