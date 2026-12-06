#!/usr/bin/env bash
# tests/linux_abi_doc_counts_check.sh — every "N `CHECK` sites" (and
# "N `check()` sites") figure in the E7 design doc must equal the count in
# the test file the same paragraph cites.
#
# ─── Why this exists ───────────────────────────────────────────────────────
# §10 drifted from the tree twice in the same way, and both times the doc read
# as authoritative:
#
#   * "51 checks" (errno map) and "64 checks" (syscall table) were run totals
#     sitting in Appendix A/B as if they were present-tense sizes;
#   * the source guard was said to carry "126 clauses", which was only its
#     numbered labels — the file had 151 clause ids.
#
# The appendices now say "N `CHECK` sites today" precisely so a reader can
# check them, but nothing checked them. A figure that tracks a file is a fact
# about that file, so it can be verified by reading the file, and only by
# reading the file — which is what this guard does.
#
# ─── What counts as a site (the audit's rule, kept identical) ──────────────
#   CHECK sites    — every occurrence of `CHECK(` in the file MINUS the
#                    `#define CHECK(` line that declares the macro.
#   check() sites  — every occurrence of `check(` MINUS the `void check(int`
#                    definition; the FPU test uses that lowercase helper, so
#                    the doc writes `check()` there.
# Both are source counts, not run counts: a CHECK inside a loop is one site
# even though a run prints it many times. That is the distinction the old
# 51/64 figures lost.
#
# ─── Which file a figure belongs to ────────────────────────────────────────
# Figures and their file share one blank-line-separated paragraph. Within a
# paragraph this guard takes the most recent `tests/....(c|sh)` path before
# the figure — the doc's own habit is "`tests/x_host_test.c` (N `CHECK`
# sites ...)", including in the long Appendix rows. A figure with no such
# path, or a path absent from the tree, is a FAILURE: the guard never assumes.
#
# ─── The extractor cannot silently skip a figure ──────────────────────────
# The phrase "`CHECK` sites" (and "`check()` sites") is counted independently
# of the regex that pairs a NUMBER with it, and the guard fails when it finds
# fewer pairs than phrases. This is not hypothetical: the first version
# required exactly one space before the backtick, so the doc's line-broken
# "(19\n  `CHECK` sites over tables that loop)" produced no pair, and the run
# still printed "0 violations" for the other fifteen. A count that vanishes
# must look like a failure, not like a smaller clean run.
#
# It runs under tests/run_checks.sh (the `tests/*_check.sh` glob), so CI's
# guard step and deploy.sh's gate run it. It is SOURCE-ONLY: no boot, no
# build, no cluster, nothing to skip — so it carries no `GUARD-KIND` marker.
# Removing a figure from the doc is a documentation decision this guard does
# not police; changing a figure without changing the file is what it stops.
#
# Usage: tests/linux_abi_doc_counts_check.sh [doc-path]
# Exit: 0 pass, 1 a figure mismatches (or none were found), 2 doc missing.
set -u
cd "$(dirname "$0")/.."   # repo root, so the doc's paths resolve

DOC="${1:-docs/AeroSLS-Linux-ABI-Shim-Design-v0.1.md}"
if [ ! -f "$DOC" ]; then
    echo "ABORT: $DOC not found -- run from a checkout that has the design doc" >&2
    exit 2
fi

# One record per figure: "file <TAB> CHECK|check <TAB> figure". Paragraphs are
# joined to one line first, then scanned left to right so the "most recent
# tests/ path" is the file a human would read the figure against.
pairs="$(
    awk '
    BEGIN { RS = "" }
    {
        para = $0
        gsub(/\r/, "", para)
        gsub(/\n/, " ", para)
        rest = para
        cur = ""
        while (match(rest, /tests\/[A-Za-z0-9_.\/-]+\.(c|sh)|[0-9]+[ \t]+`(CHECK|check\(\))` sites/)) {
            tok = substr(rest, RSTART, RLENGTH)
            if (tok ~ /^tests\//) {
                cur = tok
            } else {
                fig = tok
                sub(/ .*/, "", fig)
                kind = (tok ~ /check\(\)/) ? "check" : "CHECK"
                print cur "\t" kind "\t" fig
            }
            rest = substr(rest, RSTART + RLENGTH)
        }
    }' "$DOC"
)"

# Phrase census, independent of the extractor: every phrase must yield a pair.
phrase_check=$(grep -o '`CHECK` sites' "$DOC" | wc -l | tr -d ' ')
phrase_checkfn=$(grep -o '`check()` sites' "$DOC" | wc -l | tr -d ' ')
got_check=$(printf '%s\n' "$pairs" | awk -F'\t' '$2 == "CHECK" { n++ } END { print n + 0 }')
got_checkfn=$(printf '%s\n' "$pairs" | awk -F'\t' '$2 == "check" { n++ } END { print n + 0 }')

if [ $((phrase_check + phrase_checkfn)) -eq 0 ]; then
    echo "FAIL  no \"N \`CHECK\` sites\" figures found in $DOC -- a guard that inspects nothing protects nothing"
    exit 1
fi

if [ "$got_check" -lt "$phrase_check" ] || [ "$got_checkfn" -lt "$phrase_checkfn" ]; then
    echo "FAIL  extractor read $got_check of $phrase_check \`CHECK\` sites phrases and $got_checkfn of $phrase_checkfn \`check()\` sites phrases -- a figure was skipped"
    exit 1
fi

fails=0
verified=0
while IFS=$'\t' read -r file kind fig; do
    [ -n "$file" ] || {
        echo "FAIL  a $kind sites figure ($fig) has no tests/ path before it in its paragraph"
        fails=$((fails + 1))
        continue
    }
    if [ ! -f "$file" ]; then
        echo "FAIL  $file: cited by the doc but absent from the tree"
        fails=$((fails + 1))
        continue
    fi

    if [ "$kind" = "CHECK" ]; then
        total=$(grep -o 'CHECK(' "$file" | wc -l | tr -d ' ')
        defs=$(grep -E '^[[:space:]]*#define[[:space:]]+CHECK\(' "$file" \
                   | grep -o 'CHECK(' | wc -l | tr -d ' ')
    else
        total=$(grep -oE '(^|[^[:alnum:]_])check\(' "$file" | wc -l | tr -d ' ')
        defs=$(grep -cE 'void[[:space:]]+check\(int' "$file")
    fi
    actual=$((total - defs))
    verified=$((verified + 1))

    if [ "$actual" -ne "$fig" ]; then
        echo "FAIL  $file: doc says $fig \`$kind\` sites, file has $actual"
        fails=$((fails + 1))
    fi
done < <(printf '%s\n' "$pairs")

echo "linux_abi_doc_counts_check: $verified figures verified ($phrase_check \`CHECK\` and $phrase_checkfn \`check()\` phrases), $fails violations"
[ "$fails" -eq 0 ]
