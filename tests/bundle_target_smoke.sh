#!/usr/bin/env bash
# tests/bundle_target_smoke.sh — proves the Makefile `bundle` target's teeth
# bite: every failure path exits non-zero and leaves kernel/webapp_bundle.c
# byte-identical, and only a run where every step succeeds replaces it.
#
# ─── Why this exists ───────────────────────────────────────────────────────
# The target is the ONLY way the compiled-in Navigator webapp is regenerated,
# and the file it writes is tracked and canonical (tests/webapp_bundle_guard
# _check.sh enforces that; CI and the deploy build the kernel from it). Its
# failure modes are therefore not "a build failed", they are "the canonical
# file was damaged":
#
#   * it used to redirect tools/bundle_webapp.py straight into the tracked
#     file, so an interpreter failure left it at ZERO BYTES -- a truncated
#     webapp committed by whoever ran the next `git add -A`;
#   * it used to run the frontend build under `|| true`, so a failed build
#     was silently re-bundled from whatever stale ../slsos-sim/dist existed,
#     and the run still looked successful.
#
# Neither failure needs a compiler or a frontend to reproduce, and neither is
# caught by the byte guard: a zero-byte bundle fails the guard's internal
# consistency half, but only AFTER it has been committed, and a stale-but-
# consistent bundle passes both halves. So the target's own all-or-nothing
# contract is what this smoke pins down.
#
# ─── How the teeth are planted ─────────────────────────────────────────────
# No compiler, no node, no ../slsos-sim, no network: the REAL recipe text is
# extracted out of the Makefile (so this smoke cannot drift from the target
# it tests -- editing the target without keeping this behaviour breaks it),
# make's `$$` escapes are rewritten back to `$`, and the recipe is run with
# `bash` in a temp dir whose ../slsos-sim is a sibling of that temp dir.
# Stub `npm` and `python3` placed first on PATH select the path under test.
# The repo's own files are never touched.
#
# Each tooth asserts FOUR things, because "exited non-zero" alone is too weak
# a claim -- a syntax error in the recipe also exits non-zero:
#   1. the exit status is non-zero;
#   2. the planted "sentinel" bundle is byte-identical afterwards;
#   3. the failure message names the step that failed (so a different
#      failure cannot stand in for the intended one);
#   4. no .webapp_bundle.* temp file is left in kernel/.
#
# ─── Why it is smoke.sh, not *_check.sh ────────────────────────────────────
# run_checks.sh globs tests/*_check.sh and deploy.sh gates on that same set.
# This script exercises a Makefile target that BUILDS a frontend; it must not
# run inside the deploy gate. It is source-only (bash + awk + sed only), so
# run_source_smokes.sh covers it on every push, independent of the kernel
# build.
#
# Exit: 0 if every tooth bit, 1 if any did not, 2 if the recipe could not be
# extracted or a prerequisite is missing.
set -u

cd "$(dirname "$0")/.."   # repo root
# A `python3` that actually runs: on Windows, PATH's python3 is the Store
# alias (exit 49), which aborts this smoke instead of proving its teeth.
. "$(dirname "$0")/usable_python.sh" || exit 2

SENTINEL='SENTINEL BUNDLE -- no failing run may touch this file'
pass=0; fail=0
ok()  { echo "ok:   $1"; pass=$((pass+1)); }
bad() { echo "FAIL: $1"; fail=$((fail+1)); }

# ─── Prerequisites ─────────────────────────────────────────────────────────
[ -f Makefile ] || { echo "ABORT: Makefile not found; run from the repo root." >&2; exit 2; }
for tool in awk sed grep find mktemp cmp wc; do
    command -v "$tool" >/dev/null 2>&1 || { echo "ABORT: $tool not found." >&2; exit 2; }
done

ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT HUP INT TERM
WS="$ROOT/ws"          # stands in for the repo root the recipe runs in
SIB="$ROOT/slsos-sim"  # the ../slsos-sim the recipe looks for
STUBS="$ROOT/bin"
RECIPE="$ROOT/recipe.sh"
OUT="$ROOT/stdout"
ERR="$ROOT/stderr"
SNAP="$ROOT/sentinel"
mkdir -p "$STUBS"

# The tracked bundle's bytes BEFORE any arm runs. Every tooth plants into
# $WS, but a tooth whose path resolved outside the sandbox would land on the
# real file -- and a final "the file still exists and is non-empty" check
# would be satisfied by the stub's two-line output. So the last arm compares
# byte-for-byte against these pre-run bytes instead.
[ -f kernel/webapp_bundle.c ] || {
    echo "ABORT: kernel/webapp_bundle.c not found -- nothing to protect." >&2; exit 2; }
cp kernel/webapp_bundle.c "$ROOT/repo_bundle.before" || {
    echo "ABORT: cannot snapshot kernel/webapp_bundle.c." >&2; exit 2; }

# ─── Extract the real `bundle` recipe ──────────────────────────────────────
# Makefile recipe lines are tab-prefixed, continuation lines end in `\`, `@`
# suppresses echoing (meaningless to bash) and `$$` is make's escape for a
# literal `$`. Strip the first two, unescape the third, and the result is the
# shell the target actually runs -- one `set -eu` script.
awk '
  /^bundle:/ { f=1; next }
  f && /^\t/ { print; next }
  f { exit }
' Makefile | sed -e 's/^\t*//' -e 's/^@//' -e 's/\$\$/$/g' > "$RECIPE"

# A recipe that failed to extract -- or was rewritten into something that no
# longer has these steps -- would make every tooth below pass vacuously (a
# missing SIB check exits non-zero for the wrong reason, an empty script exits
# 0 for the success arm). Fail closed on the shape of what was extracted.
for marker in 'set -eu' 'SIB=../slsos-sim' 'npm run build' 'bundle_webapp.py' \
              'mktemp kernel/.webapp_bundle' '_bundle_table' 'mv -f'; do
    if ! grep -qF -- "$marker" "$RECIPE"; then
        echo "ABORT: the extracted bundle recipe does not contain '$marker'." >&2
        echo "       The target was restructured; update this smoke's extraction" >&2
        echo "       (and its teeth) rather than letting it pass on nothing." >&2
        exit 2
    fi
done
if grep -qF '$$' "$RECIPE"; then
    echo "ABORT: recipe extraction left make's \$\$ escapes behind -- the shell" >&2
    echo "       would see them as its own PID instead of the intended command." >&2
    exit 2
fi
echo "extracted $(wc -l < "$RECIPE") lines of the real bundle recipe"
echo

# ─── Stubs: which step fails is chosen by BUNDLE_SMOKE_SCEN ────────────────
cat > "$STUBS/npm" <<'SH'
#!/usr/bin/env bash
case "${BUNDLE_SMOKE_SCEN:-}" in
    buildfail) echo "stub npm: the frontend build exploded" >&2; exit 3 ;;
    nodist)    exit 0 ;;   # "succeeds" without producing dist/
    *)         mkdir -p dist && printf '<html>fresh build</html>\n' > dist/index.html ;;
esac
SH
cat > "$STUBS/python3" <<'SH'
#!/usr/bin/env bash
case "${BUNDLE_SMOKE_SCEN:-}" in
    genfail) echo "stub python3: traceback" >&2; exit 1 ;;
    empty)   exit 0 ;;     # exits 0 but writes nothing
    *)       printf 'static const uint8_t _bundle_x[] = { 0x00 };\nstatic const struct BundleAsset _bundle_table[] = { { 0, 0, 0, 0 } };\n' ;;
esac
SH
chmod +x "$STUBS/npm" "$STUBS/python3"

# plant <sibling: yes|no> — fresh sandbox, sentinel bundle, optional sibling.
plant() {
    rm -rf "$WS" "$SIB"
    mkdir -p "$WS/kernel" "$WS/tools"
    printf '%s\n' "$SENTINEL" > "$WS/kernel/webapp_bundle.c"
    cp "$WS/kernel/webapp_bundle.c" "$SNAP"
    [ "$1" = "yes" ] && mkdir -p "$SIB"
    return 0
}

# run_recipe <scen> — run the extracted recipe from the sandbox's repo root.
run_recipe() {
    ( cd "$WS" && BUNDLE_SMOKE_SCEN="$1" PATH="$STUBS:$PATH" \
        bash "$RECIPE" ) > "$OUT" 2> "$ERR"
}

# expect_failure <name> <scen> <sibling yes|no> <stderr phrase that must appear>
expect_failure() {
    local name="$1" scen="$2" sib="$3" phrase="$4" problems=""
    plant "$sib"
    run_recipe "$scen"
    local rc=$?

    [ "$rc" -ne 0 ] || problems="$problems exit=$rc (want non-zero);"
    if ! cmp -s "$SNAP" "$WS/kernel/webapp_bundle.c"; then
        problems="$problems kernel/webapp_bundle.c CHANGED;"
    fi
    grep -qF -- "$phrase" "$ERR" || problems="$problems stderr lacks '$phrase';"
    local temps
    temps="$(find "$WS/kernel" -name '.webapp_bundle.*' 2>/dev/null | wc -l)"
    [ "$temps" -eq 0 ] || problems="$problems $temps temp file(s) left;"

    if [ -z "$problems" ]; then
        ok "$name: exit $rc, bundle untouched, step named in stderr"
    else
        bad "$name:$problems"
        printf '%s\n' "--- stdout was:" "$(cat "$OUT")" "--- stderr was:" "$(cat "$ERR")" \
            | sed 's/^/        /'
    fi
}

echo "=== teeth: every failure path must leave the tracked bundle alone ==="
echo

# 1. The sibling checkout is missing entirely. The old recipe's `cd` failed
#    under `|| true`, so it silently bundled whatever dist/ was on disk.
expect_failure "missing ../slsos-sim" missing no \
    "not found -- the frontend checkout is required"

# 2. The frontend build itself fails. The old recipe's `|| true` swallowed
#    exactly this, then re-bundled a stale dist and reported success.
expect_failure "frontend build fails" buildfail yes \
    "frontend build in ../slsos-sim failed"

# 3. The build "succeeds" but leaves no dist/ to bundle.
expect_failure "build leaves no dist/" nodist yes \
    "dist not found after a successful build"

# 4. The generator fails. This is the truncation case: the old recipe's
#    redirection had already emptied the tracked file by the time it ran.
expect_failure "generator fails" genfail yes \
    "python3 tools/bundle_webapp.py"

# 5. The generator exits 0 but emits nothing usable. "Succeeded" is not
#    enough; the output must actually be a bundle.
expect_failure "generator emits nothing" empty yes \
    "generated output is empty or missing _bundle_table"

echo
echo "=== control: a run where every step succeeds must replace it ==="
echo

plant yes
run_recipe good
rc=$?
problems=""
[ "$rc" -eq 0 ] || problems="$problems exit=$rc (want 0);"
if cmp -s "$SNAP" "$WS/kernel/webapp_bundle.c"; then
    problems="$problems bundle was NOT replaced;"
fi
grep -qF '_bundle_table' "$WS/kernel/webapp_bundle.c" 2>/dev/null \
    || problems="$problems replaced bundle lacks _bundle_table;"
temps="$(find "$WS/kernel" -name '.webapp_bundle.*' 2>/dev/null | wc -l)"
[ "$temps" -eq 0 ] || problems="$problems $temps temp file(s) left;"

if [ -z "$problems" ]; then
    ok "all steps succeed: exit 0, bundle replaced, no temp left"
else
    bad "all steps succeed:$problems"
    printf '%s\n' "--- stdout was:" "$(cat "$OUT")" "--- stderr was:" "$(cat "$ERR")" \
        | sed 's/^/        /'
fi

# ─── The repo itself must be untouched ─────────────────────────────────────
# Every arm above ran in a temp dir, so the only way this can differ is a
# path escaping the sandbox -- and the stub generator writes two lines of
# stub C, which is non-empty and would sail past an "exists and is non-empty"
# check. Compare against the pre-run bytes instead: same file, same size,
# same content, or this smoke just damaged the canonical bundle.
if cmp -s "$ROOT/repo_bundle.before" kernel/webapp_bundle.c; then
    ok "the repo's kernel/webapp_bundle.c is byte-identical to its pre-run bytes"
else
    bad "kernel/webapp_bundle.c DIFFERS from its pre-run bytes -- a tooth escaped"
    echo "         its sandbox and wrote into the repo. Restore it with:"
    echo "             git checkout -- kernel/webapp_bundle.c"
fi

echo
echo "---- passed=$pass failed=$fail"
[ "$fail" -eq 0 ] || exit 1
