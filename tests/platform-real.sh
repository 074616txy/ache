#!/bin/bash
# Real-hardware execution checks for the cross targets.
#
# tests/run.sh validates windows-x86_64, macos-arm64 and
# linux-arm64 output structurally (and linux-arm64 under
# qemu when present). Structural validation cannot prove
# loader acceptance: a PE the Windows loader rejects, a
# Mach-O dyld refuses, or an ELF whose syscalls differ on
# real arm64 hardware all pass format parsing. This
# script closes that gap on a machine that actually is
# the target: run it on a Mac (Darwin arm64), on Windows
# (MSYS2/Git Bash, x86_64), or on Linux arm64, and it
# builds probe programs with the unified compiler, runs
# the produced binaries, and checks stdout, stderr and
# exit codes exactly.
#
# Usage:
#   tests/platform-real.sh [target ...]
#
# With no arguments every known target is considered and
# the ones that do not match this host are reported as
# SKIP, never as PASS. Naming a target explicitly makes
# a host mismatch a failure, so CI on a real machine
# cannot silently skip the check it was asked to run.
#
# The unified compiler is taken from $ACHE_BIN when set;
# otherwise it is assembled and built here from the seed,
# which needs python3 and a C compiler on the host. On a
# target machine without those, build the compiler
# elsewhere, copy it over, and set ACHE_BIN.
set -eo pipefail

cd "$(dirname "$0")/.." || exit 1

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

# A hang is a failure, not a slow pass. timeout is GNU
# coreutils; where it is absent (stock macOS, MSYS2
# without coreutils) the checks run unwrapped.
TO=""
command -v timeout > /dev/null 2>&1 && TO="timeout 30"

host_os=$(uname -s 2>/dev/null || echo unknown)
host_arch=$(uname -m 2>/dev/null || echo unknown)
host_target=""
case "$host_os/$host_arch" in
    Darwin/arm64) host_target="macos-arm64" ;;
    Linux/aarch64|Linux/arm64) host_target="linux-arm64" ;;
    MINGW*/x86_64|MSYS*/x86_64|CYGWIN*/x86_64)
        host_target="windows-x86_64" ;;
esac
echo "host: $host_os $host_arch (target: ${host_target:-none})"

explicit=0
targets="macos-arm64 windows-x86_64 linux-arm64"
if [ $# -gt 0 ]; then
    explicit=1
    targets="$*"
fi

# Decide up front whether anything will actually run, so
# a fully-skipped invocation does not build a compiler
# for nothing, and an explicit mismatch fails fast.
will_run=""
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
        echo "SKIP $t execution (host is $host_os $host_arch)"
    fi
done
if [ -z "$will_run" ]; then
    echo "SKIP platform-real: no requested target matches this host"
    exit 0
fi

ACHE=${ACHE_BIN:-}
if [ -z "$ACHE" ]; then
    command -v python3 > /dev/null 2>&1 || {
        echo "FAIL python3 needed to assemble the compiler (or set ACHE_BIN)"
        exit 1
    }
    command -v cc > /dev/null 2>&1 || {
        echo "FAIL cc needed to build the compiler (or set ACHE_BIN)"
        exit 1
    }
    cc -O2 -o "$T/seed" seed/ache.c seed/native_build.c
    python3 tools/assemble-build.py > "$T/ache-build.ache"
    "$T/seed" check "$T/ache-build.ache" > /dev/null
    "$T/seed" emit-c "$T/ache-build.ache" > "$T/ache-build.c"
    cc -O1 -o "$T/ache" "$T/ache-build.c"
    ACHE="$T/ache"
fi
[ -x "$ACHE" ] || { echo "FAIL ACHE_BIN $ACHE is not executable"; exit 1; }

# Probe 1: recursion, arrays, maps, stdout and a nonzero
# exit code, inside the smallest target subset
# (linux-arm64: int/string/array/map).
cat > "$T/probe.ache" <<'EOF'
fn fib(n: int) -> int {
    if n < 2 { return n }
    return fib(n - 1) + fib(n - 2)
}
fn main() -> int {
    let mut a = [1, 2, 3]
    push(a, 4)
    let mut m = map_new()
    map_set(m, "k", a[3])
    print(fib(15))
    print("hi" + " " + str(map_get(m, "k")))
    return 7
}
EOF

# Probe 2: stderr, non-ASCII output bytes and a clean
# exit. Byte-exact comparison catches encoding or
# newline translation differences between loaders.
cat > "$T/probe-io.ache" <<'EOF'
fn main() -> int {
    print("héllo")
    eprint("to stderr")
    return 0
}
EOF

# Probe 3: deep recursion. A frame layout or stack
# probing bug shows up here before it shows up in fib.
cat > "$T/probe-deep.ache" <<'EOF'
fn depth(n: int) -> int {
    if n == 0 { return 0 }
    return depth(n - 1) + 1
}
fn main() -> int {
    print(depth(5000))
    return 0
}
EOF

# Probe 4: many lines for the closed-pipe check.
cat > "$T/probe-pipe.ache" <<'EOF'
fn main() -> int {
    let mut i = 0
    while i < 100000 {
        print(i)
        i += 1
    }
    return 0
}
EOF

check_run() {
    # $1 label, $2 binary, $3 want rc, $4 want stdout file,
    # $5 want stderr file
    rc=0
    $TO "$2" > "$T/got.out" 2> "$T/got.err" || rc=$?
    [ "$rc" -eq "$3" ] || {
        echo "FAIL $1 rc=$rc want $3"; exit 1; }
    cmp "$4" "$T/got.out" || {
        echo "FAIL $1 stdout differs"; exit 1; }
    cmp "$5" "$T/got.err" || {
        echo "FAIL $1 stderr differs"; exit 1; }
}

printf '610\nhi 4\n' > "$T/want.out"
: > "$T/want.err"
printf 'héllo\n' > "$T/want-io.out"
printf 'to stderr\n' > "$T/want-io.err"
printf '5000\n' > "$T/want-deep.out"

for t in $will_run; do
    ext=""
    [ "$t" = "windows-x86_64" ] && ext=".exe"

    $TO "$ACHE" build --target "$t" "$T/probe.ache" \
        -o "$T/probe$ext"
    check_run "$t probe" "$T/probe$ext" 7 \
        "$T/want.out" "$T/want.err"
    echo "PASS $t execution (recursion, array, map, exit code)"

    $TO "$ACHE" build --target "$t" "$T/probe-io.ache" \
        -o "$T/probe-io$ext"
    check_run "$t probe-io" "$T/probe-io$ext" 0 \
        "$T/want-io.out" "$T/want-io.err"
    echo "PASS $t execution (stderr, non-ASCII stdout)"

    $TO "$ACHE" build --target "$t" "$T/probe-deep.ache" \
        -o "$T/probe-deep$ext"
    check_run "$t probe-deep" "$T/probe-deep$ext" 0 \
        "$T/want-deep.out" "$T/want.err"
    echo "PASS $t execution (deep recursion)"

    # Closed pipe: the reader takes one line and leaves.
    # The producer must not hang, and must end as a clean
    # finish, a write-failure exit (2), or SIGPIPE death
    # (141) -- anything else is a runtime bug. The exact
    # outcome is platform semantics, so it is reported,
    # not pinned to one value.
    $TO "$ACHE" build --target "$t" "$T/probe-pipe.ache" \
        -o "$T/probe-pipe$ext"
    set +o pipefail
    first=$($TO "$T/probe-pipe$ext" 2> "$T/pipe.err" \
        | head -n 1)
    pipe_rc=${PIPESTATUS[0]}
    set -o pipefail
    [ "$first" = "0" ] || {
        echo "FAIL $t closed pipe first line [$first]"; exit 1; }
    case "$pipe_rc" in
        0|2|141) ;;
        *) echo "FAIL $t closed pipe rc=$pipe_rc"; exit 1 ;;
    esac
    echo "PASS $t execution (closed pipe, producer rc=$pipe_rc)"

    if [ "$t" = "macos-arm64" ]; then
        # The compiler ad-hoc signs its own output; the
        # signature must verify on the real machine.
        # Gatekeeper acceptance of a downloaded,
        # quarantined copy is a distribution property and
        # is deliberately not claimed here.
        if command -v codesign > /dev/null 2>&1; then
            codesign --verify --strict "$T/probe" || {
                echo "FAIL macos-arm64 codesign verify"; exit 1; }
            echo "PASS macos-arm64 ad-hoc signature verifies"
        else
            echo "SKIP macos-arm64 codesign verify (no codesign)"
        fi
    fi

    if [ "$t" = "windows-x86_64" ]; then
        # A frame larger than one page: the Windows x64
        # ABI requires stack probing for fixed frames
        # over a page, and only a real loader/kernel
        # proves the probe and unwind data are accepted.
        {
            echo 'fn wide() -> int {'
            i=0
            while [ "$i" -lt 300 ]; do
                echo "    let v$i = $i"
                i=$((i + 1))
            done
            printf '    return v0'
            i=1
            while [ "$i" -lt 300 ]; do
                printf ' + v%s' "$i"
                i=$((i + 1))
            done
            echo ''
            echo '}'
            echo 'fn main() -> int {'
            echo '    print(wide())'
            echo '    return 0'
            echo '}'
        } > "$T/probe-wide.ache"
        printf '44850\n' > "$T/want-wide.out"
        $TO "$ACHE" build --target "$t" \
            "$T/probe-wide.ache" -o "$T/probe-wide$ext"
        check_run "$t probe-wide" "$T/probe-wide$ext" 0 \
            "$T/want-wide.out" "$T/want.err"
        echo "PASS $t execution (large stack frame)"
    fi
done

echo "ALL PLATFORM-REAL TESTS PASS"
