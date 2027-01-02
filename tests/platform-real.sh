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
# The unified compiler is taken from $ACHE_BUILD_BIN
# (ACHE_BIN elsewhere in this repo means the seed/checker
# binary, which has no --target). The pinned stage0 is a
# Linux x86-64 binary and cannot run on the hosts this
# script targets, so build the compiler elsewhere, copy
# it over, and set ACHE_BUILD_BIN.
# Run it as ./tests/platform-real.sh or with bash; it is
# not sh-portable (pipefail, PIPESTATUS).
if [ -n "${ACHE_REQUIRE_SANITIZE:-}" ]; then echo "FAIL sanitizer required but C seed sources are gone"; exit 1; fi
set -eo pipefail

# Pin a relative TMPDIR against the caller's cwd before
# changing directory, and refuse a Windows-style value
# inherited into MSYS/Git Bash, which mktemp cannot use.
case "${TMPDIR:-}" in
    ''|/*) ;;
    *\\*|?:*) echo "FAIL TMPDIR is not a POSIX path: $TMPDIR"; exit 1 ;;
    *) TMPDIR="$PWD/$TMPDIR" ;;
esac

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

# A hang is a failure, not a slow pass. Only a verified
# GNU/BusyBox timeout is trusted: stock macOS has none
# (Homebrew installs gtimeout), and on Windows the
# System32 timeout.exe waits instead of running its
# arguments, so existence alone proves nothing. Where
# no trusted timeout exists the checks run unwrapped
# and say so.
TO=""
for cand in timeout gtimeout; do
    if command -v "$cand" > /dev/null 2>&1 && \
       "$cand" --version 2>&1 | grep -qi 'GNU coreutils\|BusyBox'; then
        TO="$cand 30"
        break
    fi
done
[ -n "$TO" ] || echo "note: no trusted timeout found; checks run unwrapped"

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
            echo "note: Rosetta shell on Apple Silicon hardware"
        fi
        ;;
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

ACHE=${ACHE_BUILD_BIN:-}
# The pinned stage0 is a Linux x86-64 binary and cannot run
# on any host this script targets, so there is no in-tree
# fallback: build the unified compiler elsewhere, copy it
# over, and point ACHE_BUILD_BIN at it.
[ -n "$ACHE" ] || {
    echo "FAIL set ACHE_BUILD_BIN to a unified ache binary for this host"
    exit 1
}
[ -x "$ACHE" ] || { echo "FAIL ACHE_BUILD_BIN $ACHE is not executable"; exit 1; }
"$ACHE" build --help 2>/dev/null | grep -q '^usage: ache build --target <target>' || {
    echo "FAIL $ACHE is not a unified ache build --target binary"; exit 1; }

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

# Probe 4: a runtime trap keeps prior stdout, reports
# on stderr and exits 1 -- distinct from a crash.
cat > "$T/probe-trap.ache" <<'EOF'
fn main() -> int {
    print("before")
    let mut xs = [1, 2, 3]
    print(xs[5])
    print("after")
    return 0
}
EOF

# Probe 5: many lines for the closed-pipe check.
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

# Probe 6: the aggregate half of the documented
# macos-arm64 subset -- struct, enum, match, float and
# a full six-argument call. The generic probes above
# stay inside the smallest target subset, so without
# this a macOS claim covering aggregates would rest on
# structural validation alone.
cat > "$T/probe-agg.ache" <<'EOF'
struct P {
    x: int,
    y: int
}
enum E {
    A(int),
    B
}
fn sum6(a: int, b: int, c: int, d: int, e: int, f: int) -> int {
    return a + b + c + d + e + f
}
struct Q {
    x: int
}
let mut g = Q(match E.A(41) { E.A(v) => v + 1, E.B => 0 })
fn main() -> int {
    let p = P(3, 4)
    let e = E.A(41)
    let r = match e {
        E.A(v) => v + 1,
        E.B => 0
    }
    print(sum6(1, 2, 3, 4, 5, 6))
    print(p.x * p.y + r)
    print(1.5 + 2.25)
    print(g.x)
    let mut i = 0
    let mut s = 0.0
    while i < 200000 {
        s += 1.5
        i += 1
    }
    print(s)
    return 3
}
EOF

check_run() {
    # $1 label, $2 binary, $3 want rc, $4 want stdout file,
    # $5 want stderr file
    rc=0
    $TO "$2" < /dev/null > "$T/got.out" 2> "$T/got.err" || rc=$?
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
printf 'before\n' > "$T/want-trap.out"
printf 'index out of bounds: 5 (len 3)\n' > "$T/want-trap.err"
printf '21\n54\n3.75\n42\n300000.0\n' > "$T/want-agg.out"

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

    $TO "$ACHE" build --target "$t" "$T/probe-trap.ache" \
        -o "$T/probe-trap$ext"
    check_run "$t probe-trap" "$T/probe-trap$ext" 1 \
        "$T/want-trap.out" "$T/want-trap.err"
    echo "PASS $t execution (trap keeps stdout, exits 1)"

    # Closed pipe: the reader takes one line and leaves.
    # The producer must not hang and must not finish
    # cleanly: 100000 lines cannot fit the pipe buffer,
    # so rc 0 means EPIPE handling never engaged. The
    # two coherent outcomes are SIGPIPE death (141,
    # empty stderr) or, when the launcher inherited an
    # ignored SIGPIPE, write-failure exit 2 with its
    # message.
    $TO "$ACHE" build --target "$t" "$T/probe-pipe.ache" \
        -o "$T/probe-pipe$ext"
    # PIPESTATUS must be read from the pipeline itself,
    # not from inside a command substitution, where it
    # describes the assignment and is always 0.
    set +o pipefail
    $TO "$T/probe-pipe$ext" < /dev/null 2> "$T/pipe.err" \
        | head -n 1 > "$T/first.txt"
    pipe_rc=${PIPESTATUS[0]}
    set -o pipefail
    first=$(cat "$T/first.txt")
    [ "$first" = "0" ] || {
        echo "FAIL $t closed pipe first line [$first]"; exit 1; }
    case "$t/$pipe_rc" in
        */141)
            [ ! -s "$T/pipe.err" ] || {
                echo "FAIL $t closed pipe stderr not empty"
                exit 1; } ;;
        */2)
            printf 'stdout: write failed\n' > "$T/want-pipe.err"
            cmp "$T/want-pipe.err" "$T/pipe.err" || {
                echo "FAIL $t closed pipe stderr differs"
                exit 1; } ;;
        *) echo "FAIL $t closed pipe rc=$pipe_rc"; exit 1 ;;
    esac
    echo "PASS $t execution (closed pipe, producer rc=$pipe_rc)"

    if [ "$t" = "macos-arm64" ]; then
        $TO "$ACHE" build --target "$t" "$T/probe-agg.ache" \
            -o "$T/probe-agg"
        check_run "$t probe-agg" "$T/probe-agg" 3 \
            "$T/want-agg.out" "$T/want.err"
        echo "PASS $t execution (struct, enum, match, float, six args, global match, float loop)"

        # Arena exhaustion: one byte past the fixed
        # 16 MiB arena traps out of memory, keeps prior
        # stdout, exits 1 -- not a crash.
        cat > "$T/probe-oom.ache" <<'EOF'
fn main() -> int {
    print("before")
    let s = repeat("x", 16777216)
    print(len(s))
    return 0
}
EOF
        $TO "$ACHE" build --target "$t" "$T/probe-oom.ache" \
            -o "$T/probe-oom"
        printf 'before\n' > "$T/want-oom.out"
        printf 'out of memory\n' > "$T/want-oom.err"
        check_run "$t probe-oom" "$T/probe-oom" 1 \
            "$T/want-oom.out" "$T/want-oom.err"
        echo "PASS $t execution (arena exhaustion traps)"

        # A frame far larger than one page whose first
        # touch is at the frame bottom (same shape as
        # the Windows probe below). arm64 macOS must
        # grow the stack across every page it spans.
        {
            echo 'fn wide(n: int) -> int {'
            echo '    if n == 999999 {'
            i=0
            while [ "$i" -lt 2048 ]; do
                echo "        let a$i = 0"
                i=$((i + 1))
            done
            echo '    }'
            echo '    let marker = 12345'
            echo '    print(marker)'
            echo '    return 7'
            echo '}'
            echo 'fn main() -> int {'
            echo '    print(wide(0))'
            echo '    return 7'
            echo '}'
        } > "$T/probe-wide.ache"
        $TO "$ACHE" build --target "$t" \
            "$T/probe-wide.ache" -o "$T/probe-wide"
        printf '12345\n7\n' > "$T/want-wide.out"
        check_run "$t probe-wide" "$T/probe-wide" 7 \
            "$T/want-wide.out" "$T/want.err"
        echo "PASS $t execution (large stack frame)"

        # proc_run: PATH search in the child environment,
        # parent-relative redirects, env overlay and
        # unset, cwd, exit/signal decoding, start-failure
        # codes and a timeout kill. The probe prints one
        # return code per case; the redirected files are
        # checked byte-exact afterwards.
        cat > "$T/probe-proc.ache" <<'EOF'
fn main() -> int {
    print(proc_run(["/bin/echo", "hello-proc"], "",
        "proc-out.txt", "", "", [], 0, 0))
    print(proc_run(["echo", "via-path"], "",
        "proc-path.txt", "", "", [], 0, 0))
    print(proc_run([], "", "", "", "", [], 0, 0))
    print(proc_run(["nonexistent-ache-xyz"], "", "",
        "", "", [], 0, 0))
    print(proc_run(["/etc/hosts"], "", "", "", "",
        [], 0, 0))
    print(proc_run(["/bin/sh", "-c", "exit 7"], "", "",
        "", "", [], 0, 0))
    print(proc_run(["/bin/sh", "-c", "kill -TERM $$"],
        "", "", "", "", [], 0, 0))
    print(proc_run(["/bin/cat"], "proc-in.txt",
        "proc-cat.txt", "", "", [], 0, 0))
    print(proc_run(["/bin/echo", "line1"], "",
        "proc-app.txt", "", "", [], 0, 0))
    print(proc_run(["/bin/echo", "line2"], "",
        "proc-app.txt", "", "", [], 0, 2))
    print(proc_run(["/bin/sh", "-c",
        "echo out-line; echo err-line >&2"], "",
        "proc-same.txt", "proc-same.txt", "", [], 0, 0))
    print(proc_run(["/bin/pwd"], "", "proc-cwd.txt",
        "", "/tmp", [], 0, 0))
    print(proc_run(["/bin/sh", "-c",
        "echo $ACHE_PROC_TEST"], "", "proc-env.txt",
        "", "", ["ACHE_PROC_TEST=from-env"], 0, 0))
    print(proc_run(["/bin/sh", "-c",
        "echo [$ACHE_PROC_TEST]"], "",
        "proc-unset.txt", "", "",
        ["ACHE_PROC_TEST"], 0, 0))
    print(proc_run(["echo", "x"], "", "", "", "",
        ["PATH=/nonexistent-ache-xyz"], 0, 0))
    print(proc_run(["/bin/sleep", "5"], "", "", "", "",
        [], 200, 0))
    print(proc_run(["/bin/true"], "", "", "", "",
        ["=x"], 0, 0))
    return 0
}
EOF
        $TO "$ACHE" build --target "$t" \
            "$T/probe-proc.ache" -o "$T/probe-proc"
        printf 'stdin-data\n' > "$T/proc-in.txt"
        printf '0\n0\n127\n127\n126\n7\n143\n0\n0\n0\n0\n0\n0\n0\n127\n124\n-1\n' \
            > "$T/want-proc.out"
        rc=0
        (cd "$T" && ACHE_PROC_TEST=inherited \
            $TO "$T/probe-proc" < /dev/null \
            > "$T/got-proc.out" 2> "$T/got-proc.err") \
            || rc=$?
        [ "$rc" -eq 0 ] || {
            echo "FAIL $t probe-proc rc=$rc"; exit 1; }
        cmp "$T/want-proc.out" "$T/got-proc.out" || {
            echo "FAIL $t probe-proc stdout differs"
            cat "$T/got-proc.out"; exit 1; }
        [ ! -s "$T/got-proc.err" ] || {
            echo "FAIL $t probe-proc stderr not empty"
            cat "$T/got-proc.err"; exit 1; }
        printf 'hello-proc\n' > "$T/want-proc-file"
        cmp "$T/want-proc-file" "$T/proc-out.txt" || {
            echo "FAIL $t probe-proc redirect differs"
            exit 1; }
        printf 'via-path\n' > "$T/want-proc-file"
        cmp "$T/want-proc-file" "$T/proc-path.txt" || {
            echo "FAIL $t probe-proc PATH search differs"
            exit 1; }
        printf 'stdin-data\n' > "$T/want-proc-file"
        cmp "$T/want-proc-file" "$T/proc-cat.txt" || {
            echo "FAIL $t probe-proc stdin differs"
            exit 1; }
        printf 'line1\nline2\n' > "$T/want-proc-file"
        cmp "$T/want-proc-file" "$T/proc-app.txt" || {
            echo "FAIL $t probe-proc append differs"
            exit 1; }
        printf 'out-line\nerr-line\n' > "$T/want-proc-file"
        cmp "$T/want-proc-file" "$T/proc-same.txt" || {
            echo "FAIL $t probe-proc same-file differs"
            exit 1; }
        printf '/private/tmp\n' > "$T/want-proc-file"
        cmp "$T/want-proc-file" "$T/proc-cwd.txt" || {
            echo "FAIL $t probe-proc cwd differs"; exit 1; }
        printf 'from-env\n' > "$T/want-proc-file"
        cmp "$T/want-proc-file" "$T/proc-env.txt" || {
            echo "FAIL $t probe-proc env differs"; exit 1; }
        printf '[]\n' > "$T/want-proc-file"
        cmp "$T/want-proc-file" "$T/proc-unset.txt" || {
            echo "FAIL $t probe-proc env unset differs"
            exit 1; }
        echo "PASS $t execution (proc_run PATH, redirects, env, cwd, timeout, start failures)"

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
            echo "FAIL macos-arm64 codesign verify (codesign missing on Darwin)"
            exit 1
        fi
    fi

    if [ "$t" = "windows-x86_64" ]; then
        # Aggregate subset without a global initializer
        # (the windows subset rejects those): struct,
        # enum with float payload, match, float printing
        # through the spliced runtime, six arguments and
        # a float loop. print(1.5) exercises join inside
        # str_float, whose byte store through r14 once
        # encoded as [rsi] for lack of REX.B and crashed
        # on real hardware while structural tests passed.
        cat > "$T/probe-win-agg.ache" <<'EOF'
struct P {
    x: int,
    y: int
}
enum Shape {
    Circle(float),
    Square(float),
    Point
}
fn area(s: Shape) -> float {
    return match s {
        Shape.Circle(r) => 3.0 * r * r,
        Shape.Square(side) => side * side,
        Shape.Point => 0.0
    }
}
fn sum6(a: int, b: int, c: int, d: int, e: int, f: int) -> int {
    return a + b + c + d + e + f
}
fn main() -> int {
    let p = P(3, 4)
    print(sum6(1, 2, 3, 4, 5, 6))
    print(p.x * p.y)
    print(1.5)
    print(area(Shape.Circle(2.0)))
    print(area(Shape.Square(3.0)))
    print(area(Shape.Point))
    print(join(["a", "b"], "-"))
    return 3
}
EOF
        $TO "$ACHE" build --target "$t" "$T/probe-win-agg.ache" \
            -o "$T/probe-win-agg$ext"
        printf '21\n12\n1.5\n12.0\n9.0\n0.0\na-b\n' \
            > "$T/want-win-agg.out"
        check_run "$t probe-win-agg" "$T/probe-win-agg$ext" 3 \
            "$T/want-win-agg.out" "$T/want.err"
        echo "PASS $t execution (struct, enum float payload, match, float print, six args, join)"

        # A frame larger than one page whose first touch
        # is at the frame bottom: the lets sit in a
        # never-taken branch, so they are counted into
        # the frame but never stored, and the marker
        # store lands below the guard page. Sequential
        # lets would touch each page in order and mask a
        # missing stack probe. The Windows x64 ABI
        # requires probing for fixed frames over a page;
        # the probe loop and .pdata/.xdata unwind tables
        # are verified here on real hardware.
        {
            echo 'fn wide(n: int) -> int {'
            echo '    if n == 999999 {'
            i=0
            while [ "$i" -lt 2048 ]; do
                echo "        let a$i = 0"
                i=$((i + 1))
            done
            echo '    }'
            echo '    let marker = 12345'
            echo '    print(marker)'
            echo '    return 7'
            echo '}'
            echo 'fn main() -> int {'
            echo '    print("before")'
            echo '    print(wide(0))'
            echo '    return 7'
            echo '}'
        } > "$T/probe-wide.ache"
        $TO "$ACHE" build --target "$t" \
            "$T/probe-wide.ache" -o "$T/probe-wide$ext"
        printf 'before\n12345\n7\n' > "$T/want-wide.out"
        check_run "$t probe-wide" "$T/probe-wide$ext" 7 \
            "$T/want-wide.out" "$T/want.err"
        echo "PASS $t execution (large stack frame, probing)"

        # Deep recursion past the 1 MiB linker-default
        # stack reserve: the PE reserves 64 MiB virtual,
        # so depth(100000) runs like Linux/macOS.
        cat > "$T/probe-deep100k.ache" <<'EOF'
fn depth(n: int) -> int {
    if n == 0 { return 0 }
    return depth(n - 1) + 1
}
fn main() -> int {
    print(depth(100000))
    return 0
}
EOF
        $TO "$ACHE" build --target "$t" \
            "$T/probe-deep100k.ache" -o "$T/probe-deep100k$ext"
        printf '100000\n' > "$T/want-deep100k.out"
        check_run "$t probe-deep100k" "$T/probe-deep100k$ext" 0 \
            "$T/want-deep100k.out" "$T/want.err"
        echo "PASS $t execution (deep recursion 100000, stack reserve)"

        # proc_run on real Windows: PATH search with the
        # .exe retry, exit codes, not-found, env override
        # and empty base, stdout redirect to a file the
        # parent then prints through a second child, and
        # a timeout that must return 124 quickly instead
        # of waiting out the child's sleep. Redirect and
        # cwd paths are relative to the probe's cwd, so
        # the probe runs from the scratch dir.
        cat > "$T/probe-win-proc.ache" <<'EOF'
fn main() -> int {
    print(proc_run(["cmd", "/c", "echo hi-from-child"],
        "", "", "", "", [], 0, 0))
    print(proc_run(["cmd.exe", "/c", "exit 7"],
        "", "", "", "", [], 0, 0))
    print(proc_run(["no-such-program-xyz"],
        "", "", "", "", [], 0, 0))
    print(proc_run([], "", "", "", "", [], 0, 0))
    print(proc_run(["cmd.exe", "/c", "echo [%ACHE_T%]"],
        "", "", "", "", ["ACHE_T=hello"], 0, 0))
    print(proc_run(["cmd.exe", "/c", "echo [%ACHE_T%]"],
        "", "proc-cap.txt", "", "",
        ["PATH=C:\\WINDOWS\\system32", "ACHE_T=only"],
        0, 1))
    print(proc_run(["cmd.exe", "/c", "type proc-cap.txt"],
        "", "", "", "", [], 0, 0))
    print(proc_run(["cmd.exe", "/c", "echo gone"],
        "", "/dev/null", "/dev/null", "", [], 0, 0))
    print(proc_run(["cmd.exe", "/c", "ping -n 6 127.0.0.1"],
        "", "/dev/null", "/dev/null", "", [], 300, 0))
    return 0
}
EOF
        $TO "$ACHE" build --target "$t" \
            "$T/probe-win-proc.ache" -o "$T/probe-win-proc$ext"
        printf 'hi-from-child\n0\n7\n127\n127\n[hello]\n0\n0\n[only]\n0\n0\n124\n' \
            > "$T/want-win-proc.out"
        (cd "$T" && check_run "$t probe-win-proc" \
            "$T/probe-win-proc$ext" 0 \
            "$T/want-win-proc.out" "$T/want.err")
        echo "PASS $t execution (proc_run PATH, exit, env, redirect, timeout)"

        # arg/arg_count on real Windows, probed through
        # proc_run: the parent reads its own argv (the
        # child path the shell passed it), then launches
        # the child with arguments proc_run must quote
        # and the child's GetCommandLineA parse must
        # return byte-identical -- a space, an empty
        # argument, an embedded quote, backslashes
        # before a quote and trailing, and a tab. The
        # child also proves arg(0) is present and that
        # a bare launch counts exactly one argument.
        cat > "$T/probe-win-args-child.ache" <<'EOF'
fn main() -> int {
    print(len(arg(0)) > 0)
    print(arg_count())
    let mut i = 1
    while i < arg_count() {
        print("[" + arg(i) + "]")
        i += 1
    }
    return 5
}
EOF
        cat > "$T/probe-win-args.ache" <<'EOF'
fn main() -> int {
    print(arg_count())
    print(arg(1))
    print(proc_run([arg(1), "hello world", "",
        "quote\"and\\back", "trailing\\", "tab\there"],
        "", "", "", "", [], 0, 0))
    print(proc_run([arg(1)], "", "", "", "", [], 0, 0))
    return 0
}
EOF
        $TO "$ACHE" build --target "$t" \
            "$T/probe-win-args-child.ache" \
            -o "$T/probe-win-args-child$ext"
        $TO "$ACHE" build --target "$t" \
            "$T/probe-win-args.ache" \
            -o "$T/probe-win-args$ext"
        printf '2\n./probe-win-args-child.exe\n1\n6\n[hello world]\n[]\n[quote"and\\back]\n[trailing\\]\n[tab\there]\n5\n1\n1\n5\n' \
            > "$T/want-win-args.out"
        rc=0
        (cd "$T" && $TO "$T/probe-win-args$ext" \
            "./probe-win-args-child$ext" \
            < /dev/null > "$T/got.out" 2> "$T/got.err") \
            || rc=$?
        [ "$rc" -eq 0 ] || {
            echo "FAIL $t probe-win-args rc=$rc"; exit 1; }
        cmp "$T/want-win-args.out" "$T/got.out" || {
            echo "FAIL $t probe-win-args stdout differs"
            exit 1; }
        cmp "$T/want.err" "$T/got.err" || {
            echo "FAIL $t probe-win-args stderr differs"
            exit 1; }
        echo "PASS $t execution (arg/arg_count via proc_run round trip)"

        # Past-the-end arg traps like the seed: prior
        # stdout kept, message on stderr, exit 1.
        cat > "$T/probe-win-arg-trap.ache" <<'EOF'
fn main() -> int {
    print("before")
    print(arg(arg_count()))
    print("after")
    return 0
}
EOF
        $TO "$ACHE" build --target "$t" \
            "$T/probe-win-arg-trap.ache" \
            -o "$T/probe-win-arg-trap$ext"
        printf 'before\n' > "$T/want-win-arg-trap.out"
        printf 'arg index out of bounds\n' \
            > "$T/want-win-arg-trap.err"
        check_run "$t probe-win-arg-trap" \
            "$T/probe-win-arg-trap$ext" 1 \
            "$T/want-win-arg-trap.out" \
            "$T/want-win-arg-trap.err"
        echo "PASS $t execution (arg trap keeps stdout, exits 1)"
    fi
done

echo "ALL PLATFORM-REAL TESTS PASS"
