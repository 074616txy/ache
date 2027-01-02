#!/bin/bash
# Thin launcher for the platform-real suite. Every
# check -- host detection, target selection, probe
# generation, cross-builds and real-hardware execution
# -- lives in tests/platform-real.ache, which is
# authoritative; this script only decides whether
# anything can run on this host, builds that file for
# the host with the unified compiler, and runs it.
# It exists because the runner must be built before it
# can check anything, and because a host matching no
# target must report SKIP without needing a compiler.
#
# Usage:
#   tests/platform-real.sh [target ...]
#
# With no arguments every known target is considered
# and the ones that do not match this host are
# reported as SKIP, never as PASS. Naming a target
# explicitly makes a host mismatch a failure, so CI on
# a real machine cannot silently skip the check it was
# asked to run.
#
# The unified compiler is taken from $ACHE_BUILD_BIN
# (ACHE_BIN elsewhere in this repo means the
# seed/checker binary, which has no --target). The
# pinned stage0 is a Linux x86-64 binary and cannot
# run on the hosts this script targets, so build the
# compiler elsewhere, copy it over, and set
# ACHE_BUILD_BIN.
#
# Residual: tests/platform-real.ache cannot build for
# linux-arm64 yet, whose driver dispatches none of the
# host builtins (read_file is the first failure), so
# on a Linux arm64 host this launcher fails loudly
# instead of skipping; real arm64 execution stays
# uncovered until that dispatch lands. Per-probe
# timeouts are enforced inside the runner through
# proc_run, so no external timeout wrapper is needed.
# Run it as ./tests/platform-real.sh or with bash; it
# is not sh-portable.
if [ -n "${ACHE_REQUIRE_SANITIZE:-}" ]; then echo "FAIL sanitizer required but C seed sources are gone"; exit 1; fi
set -o pipefail

# Pin a relative TMPDIR and a relative ACHE_BUILD_BIN
# against the caller's cwd before changing directory,
# and refuse a Windows-style TMPDIR inherited into
# MSYS/Git Bash, which mktemp cannot use.
case "${TMPDIR:-}" in
    ''|/*) ;;
    *\\*|?:*) echo "FAIL TMPDIR is not a POSIX path: $TMPDIR"; exit 1 ;;
    *) TMPDIR="$PWD/$TMPDIR" ;;
esac
case "${ACHE_BUILD_BIN:-}" in
    ''|/*) ;;
    */*) ACHE_BUILD_BIN="$PWD/$ACHE_BUILD_BIN" ;;
esac

cd "$(dirname "$0")/.." || exit 1

host_os=$(uname -s 2>/dev/null || echo unknown)
host_arch=$(uname -m 2>/dev/null || echo unknown)
host_target=""
case "$host_os/$host_arch" in
    Darwin/arm64) host_target="macos-arm64" ;;
    Darwin/x86_64)
        # A Rosetta shell on Apple Silicon still execs
        # arm64 binaries natively.
        if [ "$(sysctl -n hw.optional.arm64 2>/dev/null)" = "1" ]; then
            host_target="macos-arm64"
        fi
        ;;
    Linux/aarch64|Linux/arm64) host_target="linux-arm64" ;;
    MINGW*/x86_64|MSYS*/x86_64|CYGWIN*/x86_64)
        host_target="windows-x86_64" ;;
esac

explicit=0
targets="macos-arm64 windows-x86_64 linux-arm64"
if [ $# -gt 0 ]; then
    explicit=1
    targets="$*"
fi

# Decide up front whether anything will actually run,
# so a fully-skipped invocation needs no compiler and
# an explicit mismatch fails fast. The runner repeats
# this selection authoritatively when it runs.
will_run=""
skips=""
for t in $targets; do
    case "$t" in
        macos-arm64|windows-x86_64|linux-arm64) ;;
        *) echo "FAIL unknown target $t"; exit 1 ;;
    esac
    if [ "$t" = "$host_target" ]; then
        will_run="$will_run $t"
    elif [ "$explicit" -eq 1 ]; then
        echo "FAIL $t execution: this host is $host_os $host_arch, not $t"
        exit 1
    else
        # Held back: when the runner runs it reports
        # these SKIPs itself, authoritatively.
        skips="$skips
SKIP $t execution (host is $host_os $host_arch)"
    fi
done
if [ -z "$will_run" ]; then
    [ -n "$skips" ] && printf '%s\n' "${skips#?}"
    echo "SKIP platform-real: no requested target matches this host"
    exit 0
fi
if [ "$host_target" = "linux-arm64" ]; then
    echo "FAIL linux-arm64 execution: tests/platform-real.ache cannot build for linux-arm64 yet (host builtins such as read_file are not dispatched); real arm64 execution is uncovered"
    exit 1
fi

ACHE=${ACHE_BUILD_BIN:-}
[ -n "$ACHE" ] || {
    echo "FAIL set ACHE_BUILD_BIN to a unified ache binary for this host"
    exit 1
}
[ -x "$ACHE" ] || { echo "FAIL ACHE_BUILD_BIN $ACHE is not executable"; exit 1; }
"$ACHE" build --help 2>/dev/null | grep -q '^usage: ache build --target <target>' || {
    echo "FAIL $ACHE is not a unified ache build --target binary"; exit 1; }

T=$(mktemp -d "${TMPDIR:-/tmp}/ache-platform-real.XXXXXXXX") || {
    echo "FAIL cannot create scratch dir under ${TMPDIR:-/tmp}"
    exit 1
}
case "$T" in
    /*) ;;
    *) T="$PWD/$T" ;;
esac
trap 'rc=$?; rm -rf -- "$T" || true; exit "$rc"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
mkdir -p "$T/scratch" || {
    echo "FAIL cannot create scratch dir $T/scratch"; exit 1; }

ext=""
[ "$host_target" = "windows-x86_64" ] && ext=".exe"
"$ACHE" build --target "$host_target" \
    tests/platform-real.ache \
    -o "$T/platform-real-runner$ext" || {
    echo "FAIL cannot build tests/platform-real.ache for $host_target"
    exit 1
}

# Pass explicit targets through; with none, the runner
# considers every target and reports the non-matching
# ones as SKIP itself.
rc=0
if [ "$explicit" -eq 1 ]; then
    "$T/platform-real-runner$ext" "$ACHE" "$T/scratch" \
        $targets || rc=$?
else
    "$T/platform-real-runner$ext" "$ACHE" "$T/scratch" \
        || rc=$?
fi
[ "$rc" -eq 0 ] || exit "$rc"
echo "ALL PLATFORM-REAL TESTS PASS"
