#!/usr/bin/env bash
# tests/usable_python.sh — make `python3` mean an interpreter that actually runs.
#
# ─── Why this exists ───────────────────────────────────────────────────────
# Two thirds of the smokes plant a mutation with python3 (`python3 - "$file"
# <<'PY'`), and their guards treat an unrunnable python3 as a missing
# prerequisite (exit 2) rather than as a pass — which is correct: a matcher
# that could not run must never report the property sound.
#
# On Windows, `python3` on PATH is the Microsoft Store alias: it exits 49 and
# prints "Python was not found", while `python` is a real interpreter. Every
# python-planting tooth then aborts with "a tooth's mutation did not apply",
# and the source-only suite only ever runs on Linux — the exact silent-rot
# shape run_source_smokes.sh exists to prevent, one layer down.
#
# ─── What it does, and what it refuses to do ───────────────────────────────
# If python3 runs (exit 0 from `-c 'import sys'`), nothing happens: a host
# that is fine is left byte-for-byte alone, no PATH entry is added.
#
# If python3 does not run, the first working interpreter among python,
# python3.14 … python3.11, py gets a one-line `python3` wrapper in a fixed
# per-temp shim dir, and that dir is PREPENDED to PATH. Prepending means the
# shim is what `command -v python3` finds, so the guards' own prerequisite
# checks (which abort when python3 is missing) see a python3 that works.
#
# The dir is fixed rather than mktemp-per-run so sourcing never leaves a
# directory behind: almost every smoke installs its own EXIT trap (tab
# restore, temp tree removal), and a helper that dropped its cleanup into
# that trap would either be overwritten by the smoke's later `trap cleanup
# EXIT` or would have to append to a trap it does not own. With a fixed
# path there is nothing to clean up; a re-source rewrites the same wrapper.
#
# If no interpreter runs, this aborts (exit 2) instead of inventing one: a
# suite that cannot plant its mutations must say so, not go green.
#
# ─── Why a PATH shim and not a shell function ──────────────────────────────
# An exported bash function named python3 would leak past PATH manipulation:
# guard_port_band_smoke.sh's tooth 8 proves the guard ABORTS when python3 is
# absent by running it under `env PATH="$FAKE" bash "$CHECK"`, and an exported
# function survives that `env` because it travels in the environment, not on
# PATH. The function would make the guard find a python3 that the tooth just
# removed, and the tooth would stop biting. A shim directory is only visible
# through PATH, so that tooth keeps seeing no python3 at all.
#
# ─── How it is used ────────────────────────────────────────────────────────
# Sourced by each python-planting smoke just after it cd's to the repo root,
# so a single smoke run directly — `bash tests/env_ckpt_check_smoke.sh` — also
# gets a python3 that runs, and by the two runners before they launch their
# first script, so the smokes, the guards those smokes invoke as subprocesses
# and the python fake nodes the live smokes spawn all inherit the same
# resolved interpreter:
#
#     . "$(dirname "$0")/usable_python.sh" || exit 2
#
# Sourcing is idempotent: a second source finds python3 working (the shim) and
# does nothing. It exports SLS_PYTHON3_SHIM so a caller can report the path.

# ─── LF on stdout, always (the shim only) ──────────────────────────────────
# A usable python here also has to PRINT the way the suite assumes. Windows
# CPython opens the std streams in text mode, so every line it prints is
# "\r\n"; a guard that captures a python matcher in `$( ... )` then gets
# "kernel/kernel.c\r" from bash's line splitting and compares it against a
# path find(1) produced with LF -- so a correct Makefile reads as listing 133
# files that "do not exist". The Makefile is LF in the blob and on disk; the
# CR is manufactured by the interpreter at capture time, and
# PYTHONLEGACYWINDOWSSTDIO does not turn it off. A sitecustomize.py in the
# shim dir reconfigures the streams to emit LF, so python output is the same
# bytes here as on the Linux CI runner. It rides with the shim: a host whose
# python3 works is left byte-for-byte alone, as with PATH above.

# ─── UTF-8 mode, always ──────────────
# A usable python here also has to READ these sources the way the suite
# assumes. On Windows, Python's default text encoding is the ANSI code page,
# so an inline `open(path, encoding='utf-8')`-less matcher dies with
# UnicodeDecodeError on the first em dash or arrow in a kernel source — after
# the interpreter problem is solved, a second host-shaped abort. PEP 540's
# UTF-8 mode (PYTHONUTF8=1) makes the default encoding UTF-8 on every
# platform; a caller that set it explicitly keeps its value.
if [ -z "${PYTHONUTF8-}" ]; then
    PYTHONUTF8=1
    export PYTHONUTF8
fi

_sls_python_runs() {   # _sls_python_runs <command>
    "$1" -c 'import sys' >/dev/null 2>&1
}

if ! _sls_python_runs python3; then
    _sls_python_fallback=""
    for _sls_python_candidate in python python3.14 python3.13 python3.12 \
                                python3.11 python3.10 py; do
        command -v "$_sls_python_candidate" >/dev/null 2>&1 || continue
        if _sls_python_runs "$_sls_python_candidate"; then
            _sls_python_fallback="$_sls_python_candidate"
            break
        fi
    done

    if [ -z "$_sls_python_fallback" ]; then
        echo "ABORT: python3 does not run on this host and no fallback" >&2
        echo "       (python, python3.N, py) works either — the python-planting" >&2
        echo "       teeth cannot run, so this is an abort, never a pass." >&2
        return 2 2>/dev/null || exit 2
    fi

    _sls_python_shim="${TMPDIR:-/tmp}/sls-python3-shim"
    mkdir -p "$_sls_python_shim" || {
        echo "ABORT: cannot create the python3 shim directory." >&2
        return 2 2>/dev/null || exit 2
    }
    _sls_python_path="$(command -v "$_sls_python_fallback")"
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$_sls_python_path" \
        > "$_sls_python_shim/python3" || {
            echo "ABORT: cannot write the python3 shim." >&2
            return 2 2>/dev/null || exit 2
        }
    chmod +x "$_sls_python_shim/python3" || {
        echo "ABORT: cannot make the python3 shim executable." >&2
        return 2 2>/dev/null || exit 2
    }

    if ! cat > "$_sls_python_shim/sitecustomize.py" <<'PY'
# Written by tests/usable_python.sh (see its header): emit LF from stdout and
# stderr so a guard's $( python3 ... ) capture matches LF paths from find(1).
import sys

for _sls_stream in (sys.stdout, sys.stderr):
    try:
        _sls_stream.reconfigure(newline="\n")
    except (AttributeError, ValueError):
        pass
del _sls_stream
PY
    then
        echo "ABORT: cannot write the stdio sitecustomize." >&2
        return 2 2>/dev/null || exit 2
    fi
    PATH="$_sls_python_shim:$PATH"
    export PATH
    # The shim dir also holds the sitecustomize above; without it on the path
    # python never imports it and the CRLF translation comes back.
    PYTHONPATH="$_sls_python_shim${PYTHONPATH:+:$PYTHONPATH}"
    export PYTHONPATH
    SLS_PYTHON3_SHIM="$_sls_python_shim"
    export SLS_PYTHON3_SHIM

    echo "note: python3 is unrunnable here (the Windows Store alias exits 49);" >&2
    echo "      using $_sls_python_fallback via $SLS_PYTHON3_SHIM/python3" >&2
fi
