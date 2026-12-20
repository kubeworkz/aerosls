#!/usr/bin/env bash
# tests/linux_python_census_check_smoke.sh — proves the Python census guard bites.
#
# ─── Why this exists ───────────────────────────────────────────────────────
# tests/linux_python_census_check.sh asserts that the committed Python census
# and its no-vDSO proof still describe the designated binary, and that every
# declared vDSO backstop is proved. Every one of those refusals is a line that
# nothing in CI ever makes fail, so a regression that made the guard blind — a
# row comparison that stopped comparing, a `--candidate` that stopped being
# passed, a missing artifact reported as a skip — would keep CI green.
#
# This smoke plants six violations of six different KINDS and requires the guard
# to exit 1 naming each one:
#
#   1. `vdso-proved`      — the proof stops saying the syscall was proved, while
#                           still containing its row: the measurement is there,
#                           the statement is not.
#   2. `proof-rows`       — one ordinary row disappears from the proof. Two runs
#                           of the same image that disagree about anything but
#                           the declared calls measured different work.
#   3. `proof-candidate`  — the proof's header names another candidate. That is
#                           what a proof left behind by the wrong `--run` looks
#                           like, and it must not be read as this one's.
#   4. `census-candidate` — the census file itself is not the Python one. The
#                           guard is bound to that artifact by name, and this is
#                           the tooth that proves the binding is real rather
#                           than a comment.
#   5. `artifact-missing` — the artifact is deleted. The tool calls that "not yet
#                           censused" and aborts, which is a skip; for a file in
#                           the tree, absence is drift and must fail.
#   6. `instrument`       — the census tool gets a syntax error. bash exits 2 for
#                           it, the same code as a missing prerequisite, and an
#                           owed skip there would hide a broken instrument.
#   7. `vacuity`          — the tool exits 0 and says nothing at all. A guard that
#                           only checked the exit code would call that a pass.
#
# ─── How the teeth are planted and restored ────────────────────────────────
# Every file this smoke touches is copied into a temp dir at entry and put back
# from that copy after every tooth, so what the run leaves behind is the exact
# bytes it found — whether the copy was clean or not, and with no git needed.
# That matters here: the tool is under active development, so requiring a clean
# checkout would mean the smoke cannot run while the instrument is being edited,
# and a restore that depended on git would fail silently on a host where git
# cannot see this worktree. Each restore is checked by sha256, and a tooth whose
# mutation did not apply is a failure, not a pass.
#
# Exit: 0 if every tooth bit, 1 if any did not, 2 if a prerequisite is missing.
set -u
cd "$(dirname "$0")/.." || exit 1

guard=tests/linux_python_census_check.sh
TOOL=tools/linux_syscall_census.sh
ART=tools/linux_python_candidate_syscall_census.txt
PROOF=tools/linux_python_candidate_syscall_census_novdso.txt
fails=0

[ -f "$guard" ] || { echo "ABORT: $guard missing" >&2; exit 2; }
for f in "$TOOL" "$ART" "$PROOF"; do
    [ -f "$f" ] || { echo "ABORT: $f missing — nothing to plant a tooth in" >&2; exit 2; }
done

tmp="$(mktemp -d)"
cp "$TOOL" "$tmp/tool.bak"
cp "$ART" "$tmp/art.bak"
cp "$PROOF" "$tmp/proof.bak"
sha_of() { sha256sum "$@" | sed 's/ .*//'; }
entry_shas="$(sha_of "$TOOL" "$ART" "$PROOF")"

restore() {
    cp "$tmp/tool.bak" "$TOOL"
    cp "$tmp/art.bak" "$ART"
    cp "$tmp/proof.bak" "$PROOF"
}
restored_ok() {
    [ "$(sha_of "$TOOL" "$ART" "$PROOF")" = "$entry_shas" ]
}
trap 'restore 2>/dev/null || true; rm -rf "$tmp"' EXIT

# tooth <label> <expected-substring> <mutate> <kind: change|tool|gone>
tooth() {
    local label="$1" expected="$2" mutate="$3" kind="${4:-change}" out rc before after
    before="$(sha_of "$TOOL" "$ART" "$PROOF")"
    if ! eval "$mutate"; then
        echo "TOOTH FAIL $label — the mutation itself failed"
        fails=$((fails + 1))
        restore
        return
    fi
    case "$kind" in
        change)
            after="$(sha_of "$TOOL" "$ART" "$PROOF")"
            if [ "$before" = "$after" ]; then
                echo "TOOTH FAIL $label — mutation did not apply: the artifacts are unchanged, so the guard would run against the pristine census"
                fails=$((fails + 1))
                restore
                return
            fi
            ;;
        tool)
            [ "$(sha_of "$TOOL")" != "$(sha_of "$tmp/tool.bak")" ] || {
                echo "TOOTH FAIL $label — the tool was not modified"
                fails=$((fails + 1))
                restore
                return
            }
            ;;
        gone)
            [ ! -f "$ART" ] || {
                echo "TOOTH FAIL $label — the artifact is still there"
                fails=$((fails + 1))
                restore
                return
            }
            ;;
    esac
    out="$(bash "$guard" 2>&1)"
    rc=$?
    restore
    if [ "$rc" -eq 1 ] && printf '%s' "$out" | grep -qF "$expected"; then
        echo "TOOTH OK   $label — guard failed with: $expected"
    else
        echo "TOOTH FAIL $label — guard rc=$rc, expected failure '$expected'"
        printf '%s\n' "$out" | sed 's/^/           /'
        fails=$((fails + 1))
    fi
    restored_ok || {
        echo "TOOTH FAIL $label — the restore after this tooth was not byte-identical"
        fails=$((fails + 1))
    }
}

# 1. The proof keeps the declared syscall's row but loses the line that states it.
tooth "vdso-proved" "was declared, not measured" \
    "sed -i '/^# vdso-proved: /d' '$PROOF'"

# 2. One ordinary row disappears from the proof only.
tooth "proof-rows" "disagree in more than the declared" \
    "sed -i '/^0 read /d' '$PROOF'"

# 3. The proof belongs to a different candidate than the designation names.
tooth "proof-candidate" "is for candidate 'aerobackup'" \
    "sed -i 's/^# candidate: cpython-static\$/# candidate: aerobackup/' '$PROOF'"

# 4. The census file is not the Python one, so the guard's own binding fires
#    before the tool is even asked.
tooth "census-candidate" "not cpython-static" \
    "sed -i 's/^# candidate: cpython-static\$/# candidate: aerobackup/' '$ART'"

# 5. The committed artifact is gone. The tool would abort (a skip); the guard
#    must fail, because a committed file that vanished is drift.
tooth "artifact-missing" "is missing" \
    "mv '$ART' '$tmp/art.hidden'" gone

# 6. A syntax error in the instrument exits 2 — the "cannot check" code.
tooth "instrument" "exited 2 with no ABORT: line" \
    "printf 'if true; then\n' >> '$TOOL'" tool

# 7. The tool exits 0 and prints nothing. Only the vacuity control can see it.
tooth "vacuity" "without reporting" \
    "printf '#!/usr/bin/env bash\nexit 0\n' > '$TOOL'" tool

if restored_ok; then
    echo "RESTORE OK — tool and both artifacts are byte-identical after every tooth"
else
    echo "RESTORE FAIL — a file was not restored byte-identically"
    fails=$((fails + 1))
fi

out="$(bash "$guard" 2>&1)"
if [ $? -eq 0 ] && printf '%s' "$out" | grep -q "ok:   the Python census"; then
    echo "GUARD OK   the Python census guard passes on the pristine artifacts"
else
    echo "GUARD FAIL the guard does not pass after the artifacts were restored:"
    printf '%s\n' "$out" | sed 's/^/           /'
    fails=$((fails + 1))
fi

echo "linux_python_census_check_smoke: done, $fails teeth failed"
[ "$fails" -eq 0 ]
