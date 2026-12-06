#!/usr/bin/env bash
# tests/linux_abi_doc_counts_check_smoke.sh — proves the doc-count guard's
# teeth bite.
#
# ─── Why this exists ───────────────────────────────────────────────────────
# tests/linux_abi_doc_counts_check.sh re-derives every "N `CHECK` sites" figure
# in the design doc from the test file the paragraph cites. Its whole value is
# that a wrong or skipped count FAILS, and the way it fails is by matching text
# in a document — the least stable input in the repo. The guard's own extractor
# already went blind once during development (a figure split across a line
# break yielded no pair while the run still said "0 violations"), which is why
# it carries the phrase census. That census is only worth something if someone
# keeps making it fire.
#
# This smoke plants five failures, one per job the guard has:
#
#   1. wrong-figure    — the doc states a number the file does not carry. This
#                        is the drift the guard exists for (51/64/126). The
#                        number corrupted is DERIVED from the doc (the first
#                        "N `CHECK` sites" phrase), not hardcoded, so a
#                        legitimate change to any figure cannot break the
#                        smoke's mutation step — the tooth has to test the
#                        guard, not a remembered constant.
#   2. skipped-phrase  — the doc carries a "`CHECK` sites" phrase the extractor
#                        turns into no pair. The phrase census must catch it; a
#                        guard that verifies the figures it happens to find and
#                        says nothing about the rest is the failure mode that
#                        already shipped once.
#   3. empty-doc       — nothing to read. A guard that inspects nothing must
#                        not pass; "could not check" is never "it is fine".
#   4. clause-ids      — the doc's "N clause ids" claim against the distinct
#                        `ok "..."` ids in tests/linux_personality_check.sh.
#                        The 126 figure was this claim, not a CHECK count, so
#                        it gets its own arm.
#   5. smoke-teeth     — the doc's "N smoke teeth" claim against the `tooth `
#                        calls in tests/linux_personality_check_smoke.sh.
#
# ─── Why copies, not mutations in place ────────────────────────────────────
# The guard takes the doc path as its argument, so every tooth runs against a
# copy in a temp dir and the real design doc is never touched — no restore step
# and nothing to clobber if this is interrupted. A baseline run on the real doc
# must pass first: if it does not, the teeth prove nothing about the guard and
# this smoke aborts rather than reporting three "OK"s for a broken baseline.
#
# ─── Why it is smoke.sh, not *_check.sh ────────────────────────────────────
# run_checks.sh globs tests/*_check.sh and deploy.sh gates on the same set;
# tests/run_source_smokes.sh globs tests/*_smoke.sh, so this one is picked up
# with the other source smokes. It needs only bash, sed and sha256sum.
#
# Exit: 0 if every tooth bit, 1 if any did not, 2 if the guard or doc is
# missing (or the baseline run does not pass).
set -u
cd "$(dirname "$0")/.." || exit 2

GUARD=tests/linux_abi_doc_counts_check.sh
DOC=docs/AeroSLS-Linux-ABI-Shim-Design-v0.1.md

[ -f "$GUARD" ] || { echo "ABORT: $GUARD missing" >&2; exit 2; }
[ -f "$DOC" ] || { echo "ABORT: $DOC missing — nothing to copy" >&2; exit 2; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
CASE="$tmp/case.md"
doc_sha="$(sha256sum "$DOC" | cut -d' ' -f1)"
fails=0

# Baseline: the unmutated doc must pass, or every tooth below is meaningless.
out="$(bash "$GUARD" "$DOC" 2>&1)"
rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q "0 violations"; then
    echo "BASELINE OK   the real doc passes: $(printf '%s' "$out" | tail -1)"
else
    echo "BASELINE FAIL the guard does not pass on the unmutated doc (rc=$rc):"
    printf '%s\n' "$out" | sed 's/^/              /'
    exit 2
fi

# Derive the figure to corrupt from the doc itself. Hardcoding it (242) meant a
# legitimate change to the personality figure made the mutation silently stop
# applying, which the "mutation did not apply" check would report as a broken
# tooth rather than testing the guard.
first_num="$(grep -oE '[0-9]+ `CHECK` sites' "$DOC" | head -1 | cut -d' ' -f1)"
first_ids="$(grep -oE '[0-9]+ clause ids' "$DOC" | head -1 | cut -d' ' -f1)"
first_teeth="$(grep -oE '[0-9]+ smoke teeth' "$DOC" | head -1 | cut -d' ' -f1)"
for n in "$first_num" "$first_ids" "$first_teeth"; do
    case "$n" in
        '' | *[!0-9]*)
            echo "ABORT: could not derive the figure/claim numbers from $DOC" >&2
            exit 2
            ;;
    esac
done
bogus=$((first_num + 1))
bogus_ids=$((first_ids + 1))
bogus_teeth=$((first_teeth + 1))

mutate() {
    case "$1" in
        wrong-figure)
            # shellcheck disable=SC2016 # the backticks are literal doc text
            sed -i "s/$first_num \`CHECK\`/$bogus \`CHECK\`/" "$CASE"
            ;;
        skipped-phrase)
            printf '%s\n' 'A sentence about `CHECK` sites with no number beside it.' >> "$CASE"
            ;;
        clause-ids)
            sed -i "s/$first_ids clause ids/$bogus_ids clause ids/" "$CASE"
            ;;
        smoke-teeth)
            sed -i "s/$first_teeth smoke teeth/$bogus_teeth smoke teeth/" "$CASE"
            ;;
        empty)
            : > "$CASE"
            ;;
    esac
}

# tooth <label> <expected substring> <mutation kind>
tooth() {
    local label="$1" expected="$2" kind="$3" before after
    cp "$DOC" "$CASE"
    before="$(sha256sum "$CASE" | cut -d' ' -f1)"
    mutate "$kind"
    after="$(sha256sum "$CASE" | cut -d' ' -f1)"
    if [ "$before" = "$after" ]; then
        echo "TOOTH FAIL   $label — the mutation did not apply, so the guard ran on a pristine copy"
        fails=$((fails + 1))
        return
    fi
    out="$(bash "$GUARD" "$CASE" 2>&1)"
    rc=$?
    if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -qF "$expected"; then
        echo "TOOTH OK     $label — guard exited 1 saying: $expected"
    else
        echo "TOOTH FAIL   $label — guard rc=$rc, expected failure '$expected'"
        printf '%s\n' "$out" | sed 's/^/              /'
        fails=$((fails + 1))
    fi
}

tooth "wrong-figure" "doc says $bogus \`CHECK\` sites, file has" wrong-figure
tooth "skipped-phrase" 'a figure was skipped' skipped-phrase
tooth "clause-ids" "doc says $bogus_ids clause ids, file has" clause-ids
tooth "smoke-teeth" "doc says $bogus_teeth smoke teeth, file has" smoke-teeth
tooth "empty-doc" 'no "N `CHECK` sites" figures found' empty

# The teeth never touch the real doc; prove it, and prove the guard still
# passes on it, so this smoke leaves no footprint for a later step.
if [ "$(sha256sum "$DOC" | cut -d' ' -f1)" = "$doc_sha" ]; then
    echo "RESTORE OK    the design doc is byte-identical after every tooth"
else
    echo "RESTORE FAIL  the design doc changed during the smoke"
    fails=$((fails + 1))
fi
out="$(bash "$GUARD" "$DOC" 2>&1)"
if [ $? -eq 0 ] && printf '%s' "$out" | grep -q "0 violations"; then
    echo "RESTORE OK    the guard still passes on the real doc"
else
    echo "RESTORE FAIL  the guard does not pass after the teeth ran:"
    printf '%s\n' "$out" | sed 's/^/              /'
    fails=$((fails + 1))
fi

echo "linux_abi_doc_counts_check_smoke: done, $fails teeth failed"
[ "$fails" -eq 0 ]
