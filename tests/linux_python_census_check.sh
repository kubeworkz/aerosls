#!/usr/bin/env bash
# linux_python_census_check.sh — the Python census and its vDSO proof, gated.
#
# ─── Why this exists ──────────────────────────────────────────────────────
# tests/linux_abi_census_check.sh holds the FIRST candidate's artifacts, and it
# does so through `--check` with the default designation. The Python artifacts
# (tools/linux_python_candidate_syscall_census.txt and its novel proof) were
# measured once, committed, and then held by nothing: `--candidate` is not the
# default, so the existing guard never looks at them. A committed measurement
# that nothing re-verifies is a measurement that can drift in silence — a row
# edited by hand, a proof left behind by an older build, a header re-pointed at
# another candidate — and every one of those reads the same as a fresh one.
#
# ─── What it runs ─────────────────────────────────────────────────────────
#   bash tools/linux_syscall_census.sh --check --candidate tools/linux_python_candidate.conf
#
# `--check` re-verifies the artifact's `# sha256:` against the binary the
# designation names when that binary is built here, checks the artifact's
# candidate and target against the designation, and requires every declared
# vDSO backstop to be proved by the no-vDSO proof beside it: the proof's rows
# must equal the census's rows minus the execve that started the target, plus
# the declared calls, with the declared syscall present as a real call.
#
# That is SOURCE-ONLY work: two checked-in artifacts, one checked-in
# designation, and the kernel's syscall-number header. No strace, no musl, no
# built CPython. The two modes that MEASURE (`--run`, `--prove-vdso`) need a
# Linux host and are run by hand; this guard checks what they produced.
#
# ─── What this adds to the tool's own `--check` ────────────────────────────
#   1. VACUITY. Exit 0 proves nothing by itself if the tool stopped before
#      printing its conclusions. A pass here requires BOTH "census: ok" and
#      "proof: ok", and the census line must NAME cpython-static, so a run that
#      drifted onto the default designation cannot pass as this one.
#
#   2. A DELETED ARTIFACT IS DRIFT, NOT A MISSING PREREQUISITE. The tool aborts
#      (exit 2) when a designated candidate has no artifact, which is right for
#      a candidate that was never measured and wrong here: these two files are
#      committed, so their absence is a change to the tree, not a host without
#      a toolchain. The guard checks them by name first and fails.
#
#   3. A BROKEN INSTRUMENT IS NOT A MISSING PREREQUISITE. bash exits 2 for a
#      syntax error, the same code the tool uses for a missing prerequisite, so
#      a typo in the census tool would present as an owed skip. Exit 2 without
#      an `ABORT:` line is a FAILURE here.
#
# No GUARD-KIND marker: on a Linux runner there is nothing this guard can
# legitimately be unable to do, so a skip must not be available to it.
#
# Exit: 0 pass, 1 the Python census or its proof is wrong, 2 a prerequisite
#       (the tool or the designation) is missing.
set -u
cd "$(dirname "$0")/.." || exit 1

TOOL=tools/linux_syscall_census.sh
CONF=tools/linux_python_candidate.conf
ART=tools/linux_python_candidate_syscall_census.txt
PROOF=tools/linux_python_candidate_syscall_census_novdso.txt
NAME=cpython-static

[ -f "$TOOL" ] || {
    echo "ABORT: $TOOL is missing — the census instrument is where the teeth live." >&2
    exit 2
}
[ -f "$CONF" ] || {
    echo "ABORT: $CONF is missing — there is no designation to check the artifacts against." >&2
    exit 2
}

# The artifacts are committed. If one is gone, the tool would call it "not yet
# censused" and skip; that is the wrong answer for a file that is in the tree.
for f in "$ART" "$PROOF"; do
    [ -f "$f" ] || {
        echo "FAIL: $f is missing."
        echo "      It is committed, so its absence is drift — not a host without a census."
        echo "      Regenerate both artifacts on a census host: '$TOOL --run' then '$TOOL --prove-vdso'."
        exit 1
    }
done

# The binding this guard exists for: these must be the Python artifacts.
art_name="$(sed -n 's/^# candidate: //p' "$ART" | head -1)"
if [ "$art_name" != "$NAME" ]; then
    echo "FAIL: $ART names candidate '$art_name', not $NAME."
    echo "      This guard is bound to the Python artifact; that file is not it."
    exit 1
fi

out="$(bash "$TOOL" --check --candidate "$CONF" 2>&1)"
rc=$?

case "$rc" in
    0)
        # The vacuity control: a pass must have said what it passed, for THIS
        # candidate. Either census line (with or without the sha re-check) names
        # the candidate; requiring it stops a default-designation run from
        # passing here.
        missing=""
        printf '%s' "$out" | grep -q 'census: ok' || missing="census"
        printf '%s' "$out" | grep -q 'proof: ok'  || missing="$missing proof"
        printf '%s' "$out" | grep -q "candidate $NAME" || missing="$missing the candidate name $NAME"
        if [ -n "$missing" ]; then
            echo "FAIL: $TOOL --check exited 0 without reporting: $missing"
            echo "      A pass that did not reach its own conclusions is not a pass."
            printf '%s\n' "$out" | sed 's/^/      /'
            exit 1
        fi
        printf '%s\n' "$out" | sed 's/^/      /'
        echo "ok:   the Python census still describes its designated binary, and its declared vDSO backstop is proved"
        exit 0
        ;;
    1)
        echo "FAIL: the Python census does not check out:"
        printf '%s\n' "$out" | sed 's/^/      /'
        exit 1
        ;;
    2)
        if printf '%s' "$out" | grep -q '^ABORT:'; then
            printf '%s\n' "$out" | sed 's/^/      /'
            echo "ABORT: the census tool cannot check from here — a prerequisite is missing, and that is not a pass." >&2
            exit 2
        fi
        echo "FAIL: $TOOL exited 2 with no ABORT: line in its output."
        echo "      Two means \"cannot check\", and bash also exits 2 for a syntax error, so this"
        echo "      is reported as a FAILURE rather than an owed skip — a broken instrument"
        echo "      must not be able to present as a missing prerequisite:"
        printf '%s\n' "$out" | sed 's/^/      /'
        exit 1
        ;;
    *)
        echo "FAIL: $TOOL --check exited $rc:"
        printf '%s\n' "$out" | sed 's/^/      /'
        exit 1
        ;;
esac
