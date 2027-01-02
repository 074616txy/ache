#!/usr/bin/env bash
# Native subset bootstrap: checker + encoder + lower + CLI, assembled
# by markers, must rebuild itself byte for byte without a C toolchain
# after the first generation. The assembled binary is the ache CLI:
# ache build <file.ache> [-o <output>], --help and --version.
# Linux x86-64 only.
set -euo pipefail
# There is no sanitizer leg without the C seed; requiring
# one is a failure, never a silent skip.
if [ -n "${ACHE_REQUIRE_SANITIZE:-}" ]; then
    echo "FAIL ACHE_REQUIRE_SANITIZE set but no sanitizer leg exists"
    exit 1
fi

# A relative TMPDIR is relative to the caller's directory, not
# the repository root we cd to below; pin it absolute first, or
# mktemp would create the scratch inside the checkout (or fail).
case ${TMPDIR:-} in
    ''|/*) ;;
    *) TMPDIR=$PWD/$TMPDIR ;;
esac
cd -- "$(dirname -- "$0")/.."
root=$PWD
if [[ $(uname -s) != Linux || $(uname -m) != x86_64 ]]; then
    echo "SKIP native: Linux x86-64 required"
    exit 0
fi
tmp=$(mktemp -d)
# TMPDIR may be relative; pin $tmp absolute before cd "$w" below,
# or every later "$tmp/..." and the cleanup resolve inside $w.
tmp=$(cd -- "$tmp" && pwd)
trap 'rc=$?; rm -rf -- "$tmp" || true; exit "$rc"' EXIT
# Signal traps only normalize the status to 128+signal; the EXIT
# trap does the cleanup either way (same as tests/run.sh).
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
# PASS manifest guard: a deleted PASS group or corpus
# entry fails here instead of silently shrinking the
# suite; the runtime half at the end requires every
# required PASS line to have actually been printed.
. "$root/tests/pass-manifest.sh"
PASS_MANIFEST_LOG="$tmp/pass-manifest.log"
: > "$PASS_MANIFEST_LOG"
pass_manifest_static "$root" || exit 1
w=$tmp/work
mkdir "$w"
# The entry marker must occur exactly once, with main right
# after it: assembly strips lower.ache from there and appends
# the CLI driver instead.
[[ $(grep -cx '// ---- native compiler entry' \
      compiler/native/lower.ache) == 1 ]]
[[ $(grep -A1 -x '// ---- native compiler entry' \
      compiler/native/lower.ache | tail -n 1) == 'fn main() {' ]]
{
    awk '/^fn main\(\)/{exit} {print}' compiler/check.ache
    awk '/^let mut bytes/{on=1} /^\/\/ ---- the demo program/{on=0} on' compiler/elf.ache
    awk '/^\/\/ ---- ELF writer/{on=1} /^fn main\(\)/{on=0} on' compiler/elf.ache
    awk '/^\/\/ ---- native compiler entry$/{exit} {print}' \
        compiler/native/lower.ache
    cat compiler/module.ache compiler/driver.ache
} >"$w/native.ache"
[[ $(grep -c '^fn main()' "$w/native.ache") == 1 ]]
cp compiler/lex.ache compiler/parse.ache compiler/check.ache \
   compiler/emit.ache compiler/elf.ache compiler/native/lower.ache \
   compiler/native/cli.ache compiler/module.ache compiler/driver.ache \
   examples/*.ache "$w/"
# The vision fixture is staged under a distinct name for lex/parse
# differential coverage only; it is not runnable and must never
# collide with the real examples/hello.ache staged above.
cp examples/vision/hello.ache "$w/vision-hello.ache"
# stage0 is the checked-in bootstrap compiler. Its hash is the
# trust root: tests refuse a different binary, and stage0 must
# rebuild the compiler sources to a byte-identical generation.
for key in stage0_file stage0_sha256; do
    [[ $(grep -Ec "^[[:space:]]*\"?$key\"?[[:space:]]*=" \
        bootstrap/manifest.toml || true) == 1 ]] \
        || { echo "FAIL manifest duplicate or missing $key"; exit 1; }
done
stage0_file=$(sed -n 's/^stage0_file = "\([^"]*\)"$/\1/p' bootstrap/manifest.toml)
stage0_hash=$(sed -n 's/^stage0_sha256 = "\([0-9a-f]*\)"$/\1/p' bootstrap/manifest.toml)
[[ $(sha256sum "$stage0_file" | awk '{print $1}') == "$stage0_hash" ]]
cp "$stage0_file" "$tmp/seed"
chmod 755 "$tmp/seed"
"$tmp/seed" build "$w/native.ache" -o "$tmp/N0"
cd "$w"
"$tmp/N0" build native.ache -o N1
chmod 700 N1
timeout 30 env -i PATH=/none ./N1 build native.ache -o N2
timeout 30 env -i PATH=/none ./N2 build native.ache -o N3
cmp N1 N2
cmp N2 N3
echo "PASS native fixed point: three identical generations"
# Native suite in Ache: tests/native.ache is authoritative
# for the groups whose shell originals were deleted once
# fully shadowed: seed native backend behind a cc shim,
# seed output tmp-symlink contract, compiler size and
# cold self-compile, the CLI contract, check against the
# seed, plain builds, default output naming, the CLI
# output-contract groups, the output path guard,
# selective-runtime sizes and closure probes, the
# search/string and string/path/env groups, and the
# arity, string-kind, sleep_ms void, map, struct,
# enum/match, merged-kind, string, pad/replace/fields,
# path, time/abs/min/max, array mutator, sort, env/write,
# directory/byte, stdin-arity and bool/void rejection
# groups, plus fib, float rejection, defer, join
# empty, int literal range, string match dedupe,
# copy/alias, array slice and split/join, the early
# file/try/kind/link/stat/write/lex-parse/bitwise/
# deferred/register, env/cwd, evaluation-order,
# builtin-arity, crypto, env-marker, scoped-arena,
# arena-reuse and SIMD probe groups, the lambda/
# generics/traits/patterns/interp/defer/async/channel/
# future/float-runtime subset rejections and the
# copy-aggregate group, and the
# no-toolchain cc-shim/strace group (the shim is an
# Ache program on PATH, strace runs through proc_run),
# and the early umask output-mode, rlimit, stack
# overflow, trap-only, maps/structs/globals example
# and map probe groups, and the struct,
# match/enums/types example, enum/match,
# float/reserved-name, string builtin, parse_int
# trap, string search/shaping, index_of_from trap
# and repeat trap groups, and the pad/replace/fields,
# pad trap, path builtin, time/abs/min/max, array
# mutator, for-in shrink, sort, env_get/env_has,
# write_file/append_file and list_dir probe groups,
# and the to_bytes/from_bytes, stdin, bool/void
# position, gcd/lcm, mkdir_all/copy_file, last-eleven
# rejection, builtin coverage, final-twelve, last-six,
# last argument register, frameless, identifier
# shortcut, branch condition and constant folding
# value groups, and the subset rejections, source
# module, stack parameter, global initializer,
# legal shape, dead-function, runtime trap,
# join/length and many-symbols/long-literal
# quadratic groups.
# It also re-proves the fixed
# point, whose shell form above stays as scaffolding
# (the manifest hash gates trusting the seed and the
# fixed point gates trusting N3 to build this runner).
# A failure here fails the suite. proc_run
# postdates the stage0 seed, so the runner is built with
# the just-proven N3 binary. The timeout covers its
# extra compiler builds.
mkdir -p "$tmp/native-proc"
"$w/N3" build "$root/tests/native.ache" -o "$tmp/native-runner" \
    || { echo "FAIL tests/native.ache build"; exit 1; }
timeout 180 "$tmp/native-runner" "$root" "$tmp/seed" "$tmp/native-proc" \
    > "$tmp/native-runner.out" \
    || { cat "$tmp/native-runner.out"; echo "FAIL tests/native.ache shadow checks"; exit 1; }
cat "$tmp/native-runner.out"
grep -Fxq 'PASS tests/native.ache shadow checks' "$tmp/native-runner.out" \
    || { echo "FAIL tests/native.ache (no PASS line)"; exit 1; }
pass_manifest_runtime "$root" tests/native.ache \
    "$tmp/native-runner.out" || exit 1
# Optional translation validation: Z3 obligations over decoded
# integer codegen templates (branches, constant folding, shifts,
# checked division/modulo), each with a negative control. Skips
# without python3 or libz3; ACHE_Z3=1 makes a skip a failure.
if command -v python3 >/dev/null; then
    # z3_proof.py exits 0 on a libz3 SKIP too, so the verdict
    # line decides which of PASS/SKIP this shell records; a
    # run that prints neither is a failure, not a pass.
    timeout 300 python3 -I "$root/tests/z3_proof.py" "$w/N3" \
        >"$tmp/z3.out" 2>&1 \
        || { cat "$tmp/z3.out"; echo "FAIL z3 proof"; exit 1; }
    cat "$tmp/z3.out"
    if grep -q '^PASS z3 proof' "$tmp/z3.out"; then
        echo "PASS z3 proof"
    elif grep -q '^SKIP z3 proof' "$tmp/z3.out"; then
        echo "SKIP z3 proof (libz3 not found)"
    else
        echo "FAIL z3 proof: no PASS or SKIP verdict"; exit 1
    fi
elif [[ ${ACHE_Z3:-} == 1 ]]; then
    echo "FAIL z3 proof: python3 not found (ACHE_Z3=1)"
    exit 1
else
    echo "SKIP z3 proof: python3 not found"
fi
# The seed and CLI output mode under a pinned umask and
# the rlimit_get/rlimit_set group live in
# tests/native.ache, run above (the runner pins its
# own mask with umask_set and the child build inherits
# it). The CLI output-contract groups live there too.
# The checker decides what is legal: a program the seed rejects must
# come back from the native compiler with the same stdout, stderr
# and exit status, and leave no output file.
seed_reject() {
    local want=0 got=0
    "$tmp/seed" check "$1" </dev/null \
        >"$tmp/reference.out" 2>"$tmp/reference.err" || want=$?
    rm -f rejected.bin rejected.bin.ache-tmp
    timeout 30 env -i PATH=/none ./N3 build "$1" -o rejected.bin </dev/null \
        >"$tmp/actual.out" 2>"$tmp/actual.err" || got=$?
    if [[ $want != 1 || $got != 1 || -e rejected.bin ||
          -e rejected.bin.ache-tmp ]] ||
       ! cmp "$tmp/reference.out" "$tmp/actual.out" ||
       ! cmp "$tmp/reference.err" "$tmp/actual.err"; then
        echo "FAIL native rejection of $1: status $got, seed $want"
        cat "$tmp/reference.err" "$tmp/actual.err"
        exit 1
    fi
}
# RX segment size (first program header p_filesz), for
# the everything-program probe below. The selective-
# runtime size probes themselves live in tests/native.ache.
rx_size() {
    local phoff
    phoff=$(od -An -tu8 -j 32 -N 8 "$1" | tr -d ' ')
    od -An -tu8 -j $((phoff + 32)) -N 8 "$1" | tr -d ' '
}
# The stack overflow guard group lives in
# tests/native.ache, run above.
# for-in iterates a snapshot of the elements taken at loop
# entry, matching the seed: writes and pushes through the
# source array inside the body are not visited.
cat >snapshot.ache <<'EOF'
fn main() {
    let mut ys = [10, 20, 30]
    let mut total = 0
    for y in ys {
        ys[1] = 99
        ys[2] = 88
        push(ys, 1000)
        total += y
    }
    print(total)
    print(len(ys))
    let mut ws = ["a", "b", "c"]
    for w in ws {
        ws[1] = "Z"
        ws[2] = "Y"
        print(w)
    }
}
EOF
# Differential probe helper for the groups below: build
# with N3 and the seed, run both, and compare stdout,
# stderr and exit status byte for byte. The trap-only
# paths and the maps example and map probes that used
# to sit here live in tests/native.ache.
run_probe() {
    local name=$1
    local want=${2:-0}
    timeout 30 env -i PATH=/none ./N3 build "$name.ache" -o "$name.bin"
    "$tmp/seed" build "$name.ache" -o "$name.ref"
    probe_status=0
    timeout 30 env -i PATH=/none "./$name.bin" \
        >"$tmp/actual.out" 2>"$tmp/actual.err" || probe_status=$?
    probe_ref_status=0
    timeout 30 env -i PATH=/none "./$name.ref" \
        >"$tmp/reference.out" 2>"$tmp/reference.err" || probe_ref_status=$?
    [[ $probe_status == "$want" && $probe_ref_status == "$want" ]]
    cmp "$tmp/reference.out" "$tmp/actual.out"
    cmp "$tmp/reference.err" "$tmp/actual.err"
}
# The rejection helper under a short name for the
# checker-shape rejection group below; the map,
# struct, enum and builtin rejection groups live in
# tests/native.ache.
map_reject() {
    seed_reject "$1.ache"
}
# The struct probes, match and enums/types examples,
# enum/match probes, float and reserved-name enum
# probes, string builtin probes, parse_int traps,
# string search and shaping probes, and the
# index_of_from and repeat trap groups live in
# tests/native.ache, run above. The probe helpers
# below stay for the later groups that still use them.
struct_probe() {
    local name=$1
    timeout 30 env -i PATH=/none ./N3 build "$name.ache" -o "$name.bin"
    "$tmp/seed" build "$name.ache" -o "$name.ref"
    probe_status=0
    timeout 30 env -i PATH=/none "./$name.bin" \
        >"$tmp/actual.out" 2>"$tmp/actual.err" || probe_status=$?
    probe_ref_status=0
    timeout 30 env -i PATH=/none "./$name.ref" \
        >"$tmp/reference.out" 2>"$tmp/reference.err" || probe_ref_status=$?
    [[ $probe_status == "$probe_ref_status" ]]
    cmp "$tmp/reference.out" "$tmp/actual.out"
    cmp "$tmp/reference.err" "$tmp/actual.err"
}
enum_probe() {
    local name=$1
    timeout 30 env -i PATH=/none ./N3 build "$name.ache" -o "$name.bin"
    "$tmp/seed" build "$name.ache" -o "$name.ref"
    probe_status=0
    timeout 30 env -i PATH=/none "./$name.bin" \
        >"$tmp/actual.out" 2>"$tmp/actual.err" || probe_status=$?
    probe_ref_status=0
    timeout 30 env -i PATH=/none "./$name.ref" \
        >"$tmp/reference.out" 2>"$tmp/reference.err" || probe_ref_status=$?
    [[ $probe_status == "$probe_ref_status" ]]
    cmp "$tmp/reference.out" "$tmp/actual.out"
    cmp "$tmp/reference.err" "$tmp/actual.err"
}
# The pad/replace/fields, pad trap, path builtin,
# time/abs/min/max, array mutator, for-in shrink,
# sort, env_get/env_has, write_file/append_file,
# list_dir/is_dir/mkdir and list_dir open trap
# groups live in tests/native.ache, run above.
# The to_bytes/from_bytes, stdin, bool/void position,
# gcd/lcm, mkdir_all/copy_file, last-eleven rejection,
# builtin coverage, final-twelve, last-six, last
# argument register, frameless, identifier shortcut,
# branch condition and constant folding value groups
# live in tests/native.ache, run above.
for spec in \
    'fn side() -> int { print(111); return 5 } fn main() { print(side() + 1 / 0) }' \
    'fn side() -> int { print(111); return 5 } fn main() { print(side() + 5 % 0) }' \
    'fn side() -> int { print(111); return 5 } fn main() { print(side() + (1 << 64)) }' \
    'fn side() -> int { print(111); return 5 } fn main() { print(side() + (8 >> -1)) }' \
    'fn side() -> int { print(111); return 5 } fn main() { print(side() + (-9223372036854775808 / -1)) }' \
    'fn main() { print(111); print(0 * (1 / 0)) }' \
    'fn main() { print(111); print(true && (1 / 0 == 0)) }' \
    'fn main() { print(111); let mut x = 5; x /= 0; print(x) }' \
    'fn main() { print(111); let mut x = 5; x <<= 64; print(x) }' \
    'fn main() { print(111); let mut x = -9223372036854775808; x /= -1; print(x) }'; do
    printf '%s\n' "$spec" >foldtrap.ache
    run_probe foldtrap 1
done
echo "PASS native constant folding keeps trap order"
# Loop-invariant hoisting must see every compound assignment
# as a write: a leaf updated with &=, |=, ^=, <<= or >>= in
# the body is not invariant, however invariant it looks.
cat >loopbitwise.ache <<'EOF'
fn main() {
    let b = 10
    let mut a = 6
    let mut s = 0
    let mut i = 0
    while i < 4 {
        s += a + b
        a &= 3
        i += 1
    }
    print(s)
    print(a)
    let mut c = 1
    let mut s2 = 0
    let mut j = 0
    while j < 4 {
        s2 += c + b
        c <<= 1
        j += 1
    }
    print(s2)
    print(c)
    let mut d = 5
    let mut s3 = 0
    let mut k = 0
    while k < 3 {
        s3 += d + b
        d ^= 3
        k += 1
    }
    print(s3)
    print(d)
    let mut e = 8
    let mut s4 = 0
    let mut m = 0
    while m < 3 {
        s4 += e + b
        e >>= 1
        m += 1
    }
    print(s4)
    print(e)
    let mut f = 1
    let mut s5 = 0
    let mut n = 0
    while n < 3 {
        s5 += f + b
        f |= 4
        n += 1
    }
    print(s5)
    print(f)
    let mut g = 6
    let mut s6 = 0
    for t in 0..4 {
        s6 += g + b
        g &= 3
    }
    print(s6)
    print(g)
}
EOF
run_probe loopbitwise
echo "PASS native loop hoisting sees bitwise compound assignment"
# Division and modulo by the smallest int as a constant: the
# quotient is 1 only for the smallest int itself, the
# remainder is the dividend except there. The reciprocal
# strength reduction cannot represent |divisor| = 2^63, so
# this divisor is special-cased instead of looping forever
# in its correction step.
cat >intmindiv.ache <<'EOF'
fn q(x: int) -> int { return x / -9223372036854775808 }
fn r(x: int) -> int { return x % -9223372036854775808 }
fn main() {
    let lo = -9223372036854775807 - 1
    print(q(lo))
    print(q(7))
    print(q(-5))
    print(r(lo))
    print(r(5))
    print(r(-5))
    print(r(-9223372036854775807))
    let mut z = lo
    z /= -9223372036854775808
    print(z)
    let mut w = 9
    w %= -9223372036854775808
    print(w)
    let mut i = 0
    let mut s = 0
    while i < 3 {
        s += (i - 1) % -9223372036854775808
        i += 1
    }
    print(s)
}
EOF
run_probe intmindiv
echo "PASS native constant division by the smallest int"
# The loop optimizer's name table holds 512 names. A body
# binding more than that abandons hoisting, strength
# reduction and bounds-check elimination for the loop
# instead of silently dropping the excess names, which
# would read a shadowed loop variable as unbound and drop
# the bounds check on xs[i], or hoist over a written leaf.
{
    printf '%s\n' 'fn main() {' \
        '    let xs = [10, 20, 30]' \
        '    let mut s = 0' \
        '    for i in 0..len(xs) {'
    ln_i=0
    while [[ $ln_i -lt 520 ]]; do
        printf '        let d%s = %s\n' "$ln_i" "$ln_i"
        ln_i=$((ln_i + 1))
    done
    printf '%s\n' '        let i = 100' \
        '        s = xs[i]' \
        '    }' \
        '    print(s)' \
        '}'
} >loopnames.ache
run_probe loopnames 1
{
    printf '%s\n' 'fn main() {' \
        '    let mut a = 1' \
        '    let b = 10' \
        '    let mut s = 0' \
        '    let mut i = 0' \
        '    while i < 4 {'
    ln_i=0
    while [[ $ln_i -lt 520 ]]; do
        printf '        let d%s = %s\n' "$ln_i" "$ln_i"
        ln_i=$((ln_i + 1))
    done
    printf '%s\n' '        s += a + b' \
        '        a += 1' \
        '        i += 1' \
        '    }' \
        '    print(s)' \
        '    print(a)' \
        '}'
} >loopnameslicm.ache
run_probe loopnameslicm
{
    printf '%s\n' 'fn main() {' \
        '    let xs = [10, 20, 30]' \
        '    let mut s = 0' \
        '    for i in 0..len(xs) {'
    ln_i=0
    while [[ $ln_i -lt 520 ]]; do
        printf '        let d%s = %s\n' "$ln_i" "$ln_i"
        ln_i=$((ln_i + 1))
    done
    printf '%s\n' '        let i = 100' \
        '        s += i * 3' \
        '    }' \
        '    print(s)' \
        '}'
} >loopnamessr.ache
run_probe loopnamessr
# A scan that fills the table exactly (511 dummies plus s)
# leaves no room for the loop variable itself; hoisting
# must still not treat the variable as invariant.
{
    printf '%s\n' 'fn main() {' \
        '    let b = 10' \
        '    let mut s = 0' \
        '    for i in 0..3 {'
    ln_i=0
    while [[ $ln_i -lt 511 ]]; do
        printf '        let d%s = %s\n' "$ln_i" "$ln_i"
        ln_i=$((ln_i + 1))
    done
    printf '%s\n' '        s += i * 3 + b' \
        '    }' \
        '    print(s)' \
        '}'
} >loopnamesvar.ache
run_probe loopnamesvar
echo "PASS native loop optimizer name table overflow abandons transform"
# Split scans with Knuth-Morris-Pratt over one prefix table:
# a long run of the separator's own prefix stays linear
# instead of comparing the separator from every start, and
# hits never overlap, so a full match restarts after the
# whole separator rather than falling back through the table.
cat >splitkmp.ache <<'EOF'
fn show(parts: [string]) {
    print(len(parts))
    let mut i = 0
    while i < len(parts) {
        print("[" + parts[i] + "]")
        i += 1
    }
}
fn main() {
    show(split("aaa", "aa"))
    show(split("aaaa", "aa"))
    show(split("ababab", "abab"))
    show(split("mississippi", "issi"))
    show(split("aaaaaaaaab", "aaab"))
    let s = repeat("a", 200000)
    let sep = repeat("a", 2000) + "b"
    let parts = split(s, sep)
    print(len(parts))
    print(len(parts[0]))
    let p2 = split(s, repeat("a", 999))
    print(len(p2))
    print(len(p2[len(p2) - 1]))
    let t = repeat("ab", 50000)
    print(len(split(t, "ab")))
}
EOF
run_probe splitkmp
echo "PASS native split KMP scan"
# A refused fold lowers as before, rejection included: folding
# never turns a rejection into a program, and a bool/int or
# float/int constant comparison keeps rejecting.
for src in 'fn main() { print("a" - "b") }' \
           'fn main() { print(1 + "a") }' \
           'fn main() { print(len(5)) }' \
           'fn main() { print(false && unknown_var) }' \
           'fn main() { let x = 1 print(x == true) }' \
           'fn main() { let f = true print(f == 1) }' \
           'fn main() { let f = 1.5 print(f == 1) }' \
           'fn main() { if 1 { print(1) } }' \
           'fn main() { while 1 { print(1) } }' \
           'fn main() { if true < false { print(1) } }'; do
    printf '%s\n' "$src" >fold-reject.ache
    seed_reject fold-reject.ache
done
echo "PASS native constant folding keeps rejections"
# Float compound assignment promotes an int right side, as the
# checker rules it, on locals and struct fields alike.
cat >floatcompound.ache <<'EOF'
struct P { x: float }
fn main() {
    let mut f = 1.5
    f += 1
    print(str_float(f))
    f -= 2
    print(str_float(f))
    f *= 4
    print(str_float(f))
    f /= 2
    print(str_float(f))
    let mut p = P(0.5)
    p.x += 2
    print(str_float(p.x))
    p.x *= 3
    print(str_float(p.x))
}
EOF
run_probe floatcompound
echo "PASS native float compound assignment promotion"
# The same clean rejection for shapes the checker rejects outside
# maps: reserved names beyond the dispatched builtins, assignment
# through an immutable or non-identifier index base, a local
# shadowing the function it calls, and exit used as a value.
cat >rej-reserved-lower.ache <<'EOF'
fn lower(s: string) -> string {
    return "X"
}
fn main() {
    print(lower("a"))
}
EOF
cat >rej-reserved-local.ache <<'EOF'
fn main() {
    let parse_int = 5
    print(parse_int)
}
EOF
cat >rej-index-immutable.ache <<'EOF'
fn main() {
    let mut m = map_new()
    map_set(m, "a", 1)
    let ks = map_keys(m)
    ks[0] = "z"
    print(ks[0])
}
EOF
cat >rej-index-temp.ache <<'EOF'
fn main() {
    let mut m = map_new()
    map_set(m, "a", 1)
    map_keys(m)[0] = "z"
    print(1)
}
EOF
cat >rej-shadow-call.ache <<'EOF'
fn f() -> int {
    return 7
}
fn main() {
    let f = 5
    print(f())
}
EOF
cat >rej-shadow-main.ache <<'EOF'
fn main() {
    let main = 5
    print(main())
}
EOF
cat >rej-exit-value.ache <<'EOF'
fn main() {
    print(exit(3))
}
EOF
for name in rej-reserved-lower rej-reserved-local rej-index-immutable \
            rej-index-temp rej-shadow-call rej-shadow-main \
            rej-exit-value; do
    map_reject "$name"
done
echo "PASS native checker-shape rejections"
# Bool and void are their own kinds, not int: a bool is not a map
# value or an if condition's int, a void call is not a value, a
# valued function must return on every path, and main returns int
# or nothing. The positive shapes below must still compile and run.
cat >boolvoid.ache <<'EOF'
fn yes() -> bool {
    return true
}
fn greet() {
    return print(9)
}
fn main() {
    let mut m = map_new()
    map_set(m, "a", 1)
    if map_has(m, "a") && yes() {
        print(map_get(m, "a"))
    }
    print(yes() == true)
    print(!yes())
    greet()
}
EOF
timeout 30 env -i PATH=/none ./N3 build boolvoid.ache -o boolvoid.bin
timeout 30 env -i PATH=/none ./boolvoid.bin >"$tmp/actual.out"
printf '1\n1\n0\n9\n' | cmp - "$tmp/actual.out"
echo "PASS native bool and void shapes"
# A NUL byte in a file read at runtime traps instead of becoming
# a string that map keys would conflate with its prefix, and a
# NUL in source rejects at compile time, both exactly like the
# seed.
cat >nulkey.ache <<'EOF'
fn main() {
    let mut m = map_new()
    let k = read_file("nuldata.bin")
    map_set(m, k, 42)
    print(map_len(m))
}
EOF
printf 'a\0b' >nuldata.bin
run_probe nulkey 1
printf 'fn main() { print("a\0b") }\n' >nulsrc.ache
seed_reject nulsrc.ache
echo "PASS native NUL byte rejections"
# Float: literals, arithmetic, comparisons, parse/str/print and
# the math builtins match the C backend bit for bit, including
# NaN unordered comparisons, signed zero, subnormals and the
# int-to-float promotion precision of the C backend.
cat >float.ache <<'EOF'
fn area(r: float) -> float {
    return 3.141592653589793 * r * r
}
let mut g = 1.5
let h = parse_float("2.25")
fn main() -> int {
    print(1.5 * 4.0)
    print(area(2.0))
    print(0.1 + 0.2)
    print(str_float(0.1 + 0.2))
    print(parse_float("2.5e-324"))
    print(str_float(parse_float("5e-324")))
    print(str_float(parse_float("1.7976931348623157e308")))
    print(str_float(parse_float("2.2250738585072011e-308")))
    let x = parse_float("nan")
    print(x == x)
    print(x != x)
    print(x < 1.0)
    print(x <= x)
    print(x >= x)
    print(-0.0 == 0.0)
    print(str_float(-0.0))
    print(1.0 / 0.0)
    print(-1.0 / 0.0)
    print(0.0 / 0.0)
    print(-x)
    g += 0.5
    print(g)
    print(1 + 0.5)
    print(9007199254740993 > 9007199254740992.0)
    print(9007199254740993 < 9007199254740994.0)
    print(floor(-1.5))
    print(ceil(-1.5))
    print(floor(4503599627370496.0))
    print(sqrt(2.0))
    print(str_float(sqrt(2.0)))
    print(sqrt(-1.0))
    print(sqrt(parse_float("-inf")))
    print(abs(-x))
    print(0e999)
    print(str_float(-0e999))
    print(0.0e-999)
    print(is_nan(x))
    print(is_inf(1.0 / 0.0))
    print(is_finite(1.0))
    print(abs(-2.5))
    print(str_float(min(0.0, -0.0)))
    print(str_float(max(0.0, -0.0)))
    print(min(x, 1.0))
    print(h)
    print(abs(-5))
    print(min(3, 7))
    print(max(3, 7))
    let cases = ["0.1", "1e16", "1e15", "0.0001", "0.00001",
                 "123456789.123456789", "5e-324", "4.9e-324",
                 "2.4703282292062328e-324", "1.8e308", "-1.8e308",
                 "abc", "", "1.5.5", "0x1p4", " 2.5 ", ".5", "5.",
                 "1e", "infinity", "NaN", "-0", "0e999"]
    for c in cases {
        let v = parse_float(c)
        print(str_float(v))
        print(v)
    }
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 build float.ache -o float.bin
timeout 30 env -i PATH=/none ./float.bin >"$tmp/actual.out"
"$tmp/seed" check float.ache >/dev/null
"$tmp/seed" build float.ache -o "$tmp/float.ref"
"$tmp/float.ref" >"$tmp/reference.out"
cmp "$tmp/reference.out" "$tmp/actual.out"
echo "PASS native float differential"
# A bare int literal past the signed 64-bit range rejects like
# the checker, decimal and hex alike; only a unary minus may
# carry the one-past magnitude, as the smallest int.
while IFS='|' read -r name src; do
    printf '%s\n' "$src" >intbad.ache
    seed_reject intbad.ache
done <<'EOF'
integer literal out of range 9223372036854775808|fn main() -> int { print(9223372036854775808); return 0 }
integer literal out of range 99999999999999999999999999|fn main() -> int { print(99999999999999999999999999); return 0 }
integer literal out of range 0x8000000000000000|fn main() -> int { print(0x8000000000000000); return 0 }
integer literal out of range 0xFFFF_FFFF_FFFF_FFFF|fn main() -> int { print(0xFFFF_FFFF_FFFF_FFFF); return 0 }
integer literal out of range 9223372036854775809|fn main() -> int { print(-9223372036854775809); return 0 }
integer literal out of range 92233720368547758080|fn main() -> int { print(-92233720368547758080); return 0 }
integer literal out of range 0x80000000000000000|fn main() -> int { print(-0x80000000000000000); return 0 }
integer literal out of range 92233720368547758080|fn main() -> int { print(match 0 { -92233720368547758080 => 1, _ => 2 }); return 0 }
integer literal out of range 92233720368547758081|fn main() -> int { print(-92233720368547758081); return 0 }
integer literal out of range 9223372036854775808_0|fn main() -> int { print(-9223372036854775808_0); return 0 }
integer literal out of range 0x80000000000000000|fn main() -> int { print(match 0 { -0x80000000000000000 => 1, _ => 2 }); return 0 }
EOF
# check/emit used to reject on parse_float, the next
# unsupported builtin in both files. With float support they
# compile whole and agree with the seed: check accepts
# float.ache and emit produces byte-identical C for it.
timeout 30 env -i PATH=/none ./N3 build check.ache -o check.bin
timeout 30 env -i PATH=/none ./check.bin float.ache >"$tmp/actual.out"
printf 'ok\n' | cmp - "$tmp/actual.out"
timeout 30 env -i PATH=/none ./N3 build emit.ache -o emit.bin
timeout 30 env -i PATH=/none ./emit.bin float.ache >"$tmp/actual.out"
"$tmp/seed" build emit.ache -o "$tmp/emit.ref"
"$tmp/emit.ref" float.ache >"$tmp/reference.out"
cmp "$tmp/reference.out" "$tmp/actual.out"
echo "PASS native check/emit compile and match seed"
# The negative corpus: one program per "=== name" block. The
# natively compiled check.ache must agree with the seed as well.
mkdir reject
awk '/^=== /{close(f); f = $2; gsub("/", "-", f); f = "reject/" f ".ache"
              printf "" >f; next} {print >f}' "$root/tests/native-reject.cases"
cases=0
for f in reject/*.ache; do
    seed_reject "$f"
    status=0
    timeout 30 env -i PATH=/none ./check.bin "$f" \
        >"$tmp/actual.out" 2>"$tmp/actual.err" || status=$?
    [[ $status == 1 ]]
    cmp "$tmp/reference.out" "$tmp/actual.out"
    cmp "$tmp/reference.err" "$tmp/actual.err"
    cases=$((cases + 1))
done
# A name collision after the split would silently drop a case.
[[ $cases == "$(grep -c '^=== ' "$root/tests/native-reject.cases")" ]]
echo "PASS native rejections match seed: $cases programs"
# Reserved words held for the type foundation are rejected by
# lower too, in every declaration position it lowers, so
# unchecked source cannot slip one past the native compiler.
while IFS='|' read -r name src; do
    printf '%s\n' "$src" >wordbad.ache
    status=0
    timeout 30 env -i PATH=/none ./N3 build wordbad.ache -o wordbad.unsupported \
        </dev/null >"$tmp/out" 2>"$tmp/err" || status=$?
    [[ $status == 1 && ! -e wordbad.unsupported && ! -s "$tmp/out" ]]
    grep -qF "$name" "$tmp/err"
    if "$tmp/seed" check wordbad.ache </dev/null >/dev/null 2>&1; then
        echo "seed checker accepted reserved word shape: $src"
        exit 1
    fi
done <<'EOF'
reserved name 'map'|fn map() -> int { return 1 } fn main() -> int { return 0 }
reserved name 'never'|fn f(never: int) -> int { return never } fn main() -> int { return 0 }
reserved name 'array'|let array = 1; fn main() -> int { return 0 }
reserved name 'void'|fn main() -> int { let void = 1; return 0 }
reserved name 'Err'|fn main() -> int { for Err in 0..3 { print(Err) } return 0 }
reserved name 'Future'|fn Future() -> int { return 1 }; fn main() -> int { return 0 }
EOF
echo "PASS native reserved word rejections"
# Let annotations are validated by kind in lower, never ignored:
# matching ones compile and run (including [] as a string array),
# mismatched or unknown ones reject; a bool annotation
# compiles, bool being its own native kind.
cat >annot.ache <<'EOF'
let mut g: [string] = []
fn main() -> int {
    let a: int = 40
    let b: float = 1.5
    let c: string = "s"
    let d: [int] = [1, 2]
    let mut e: [string] = []
    push(e, c)
    push(g, e[0])
    print(a + d[1])
    print(g[0])
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 build annot.ache -o annot.bin
timeout 30 env -i PATH=/none ./annot.bin >"$tmp/out"
printf '42\ns\n' | cmp - "$tmp/out"
while IFS='|' read -r name src; do
    printf '%s\n' "$src" >annotbad.ache
    status=0
    timeout 30 env -i PATH=/none ./N3 build annotbad.ache -o annotbad.unsupported \
        </dev/null >"$tmp/out" 2>"$tmp/err" || status=$?
    [[ $status == 1 && ! -e annotbad.unsupported && ! -s "$tmp/out" ]]
    grep -qF "$name" "$tmp/err"
    if "$tmp/seed" check annotbad.ache </dev/null >/dev/null 2>&1; then
        echo "seed checker accepted annotation shape: $src"
        exit 1
    fi
done <<'EOF'
let annotation type mismatch: 'string'|fn main() -> int { let x: string = 1; return 0 }
let annotation type mismatch: 'float'|fn main() -> int { let x: float = 1; return 0 }
let annotation type mismatch: '[string]'|fn main() -> int { let x: [string] = [1]; return 0 }
let annotation type mismatch: 'int'|let g: int = "hi"; fn main() -> int { return 0 }
unknown type 'Nope'|fn main() -> int { let x: Nope = 1; return 0 }
EOF
printf '%s\n' 'fn main() -> int { let x: bool = true; print(x); return 0 }' >annotbool.ache
"$tmp/seed" check annotbool.ache >/dev/null
timeout 30 env -i PATH=/none ./N3 build annotbool.ache -o annotbool.bin
timeout 30 env -i PATH=/none ./annotbool.bin >"$tmp/out"
printf '1\n' | cmp - "$tmp/out"
echo "PASS native let annotation validation"
# Array parameters and returns lower for [int], [string],
# [float] and [bool]; an empty literal fits any of them at a
# call, return or assignment. Provenance matches the checker
# (covered in run.sh): a parameter is an immutable view and a
# call result may alias one, so neither binds mutably; copy()
# is the way out.
cat >arrayflow.ache <<'EOF'
fn sum(xs: [int]) -> int { return xs[0] + xs[1] }
fn names() -> [string] { return [] }
fn first(xs: [string]) -> string { return xs[0] }
fn take(xs: [string]) -> int { return len(xs) }
fn make() -> [int] { return [1] }
fn main() -> int {
    let mut a = [3, 4]
    print(sum(a))
    print(len(names()))
    print(first(["x", "y"]))
    print(take([]))
    let mut empty: [string] = []
    empty = []
    print(len(empty))
    let mut made = copy(make())
    push(made, 2)
    print(len(made))
    return 0
}
EOF
"$tmp/seed" check arrayflow.ache >/dev/null
timeout 30 env -i PATH=/none ./N3 build arrayflow.ache -o arrayflow.bin
timeout 30 env -i PATH=/none ./arrayflow.bin >"$tmp/out"
printf '7\n0\nx\n0\n0\n2\n' | cmp - "$tmp/out"
cat >arrayfb.ache <<'EOF'
fn flen(xs: [float]) -> int { return len(xs) }
fn bfirst(xs: [bool]) -> bool { return xs[0] }
fn fmake() -> [float] { return [1.5] }
fn main() -> int {
    print(flen([1.5, 2.5]))
    print(bfirst([true, false]))
    print(fmake()[0])
    let mut fs: [float] = [parse_float("nan"), 1.0, parse_float("-inf"), 0.0, -1.0, parse_float("inf"), -parse_float("nan"), 2.5]
    sort(fs)
    let mut i = 0
    while i < len(fs) { print(fs[i]); i += 1 }
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 build arrayfb.ache -o arrayfb.bin
timeout 30 env -i PATH=/none ./arrayfb.bin >"$tmp/out"
printf '2\n1\n1.5\n-inf\n-1.0\n0.0\n1.0\n2.5\ninf\nnan\nnan\n' | cmp - "$tmp/out"
echo "PASS native array parameters and returns"
cat >qdefer.ache <<'EOF'
fn fail() -> Option[int] {
    defer print("outer defer")
    if true {
        defer print("inner defer")
        let none: Option[int] = None
        let v = none?
        print(v)
    }
    return Some(1)
}
fn failr() -> Result[int,string] {
    defer print("result defer")
    let e: Result[int,string] = Err("boom")
    let v = e?
    return Ok(v)
}
fn main() -> int {
    print(match fail() { Some(v) => v, None => -1 })
    print(match failr() { Ok(v) => v, Err(e) => -2 })
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 build qdefer.ache -o qdefer.bin
timeout 30 env -i PATH=/none ./qdefer.bin >"$tmp/out"
printf 'inner defer\nouter defer\n-1\nresult defer\n-2\n' | cmp - "$tmp/out"
echo "PASS native ? unwinds defers"
# Option and Result lower natively: constructors, match, ?,
# and the checker's rejections stay rejections.
cat >opt.ache <<'EOF'
fn pick(flag: bool) -> Option[int] {
    if flag { return Some(41) }
    return None
}
fn main() -> int {
    print(match pick(true) { Some(v) => v, None => 0 })
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 build opt.ache -o opt.bin
timeout 30 env -i PATH=/none ./opt.bin >"$tmp/out"
printf '41\n' | cmp - "$tmp/out"
printf 'fn main() -> int { let x = 1?; return x }\n' >optbad.ache
status=0
timeout 30 env -i PATH=/none ./N3 build optbad.ache -o optbad.unsupported \
    </dev/null >"$tmp/out" 2>"$tmp/err" || status=$?
[[ $status == 1 && ! -e optbad.unsupported && ! -s "$tmp/out" ]]
grep -Fxq "error 1:29: ? needs an Option or Result operand, not 'int'" "$tmp/err"
echo "PASS native option result"
# The subset rejections, source module, stack
# parameter, global initializer, legal shape,
# dead-function, runtime trap and join/length
# groups live in tests/native.ache, run above.
# Quadratic regressions. A wall-clock timeout alone cannot lock
# these out: on a loaded machine wall time inflates roughly tenfold
# while the indexed compile needs well under a second of CPU, so a
# timeout generous enough for loaded CI would also let a quadratic
# compile through on a quiet machine. Budget total CPU (user+sys,
# immune to scheduling load) instead, with a generous wall timeout
# as a backstop. The sizes below put the old quadratic paths at
# tens of seconds of CPU and the indexed paths under a second, so
# the 3s budget separates them with several-fold margin.
export LC_ALL=C
compile_budget() {
    # $1 source, $2 output, $3 total-CPU budget in seconds.
    local status=0 cpu
    TIMEFORMAT='%U %S'
    { time timeout 120 env -i PATH=/none ./N3 build "$1" -o "$2" \
        >"$tmp/cpu.out" 2>"$tmp/cpu.err"; } \
        2>"$tmp/cpu.time" || status=$?
    cpu=$(awk 'NF == 2 && $1 ~ /^[0-9]+\.[0-9]+$/ && $2 ~ /^[0-9]+\.[0-9]+$/ \
               { print $1 + $2 }' "$tmp/cpu.time")
    if [[ $status != 0 || -z $cpu ]]; then
        echo "FAIL native quadratic regression: $1 compile status $status (CPU '${cpu:-unparsed}')"
        cat "$tmp/cpu.err"
        exit 1
    fi
    if ! awk -v cpu="$cpu" -v budget="$3" \
            'BEGIN { exit !(cpu < budget) }'; then
        echo "FAIL native quadratic regression: $1 took ${cpu}s CPU, budget $3s"
        exit 1
    fi
    echo "native quadratic regression: $1 compiled in ${cpu}s CPU (budget $3s)"
}
# The many-symbols and long-literal quadratic
# groups live in tests/native.ache, run above
# (CPU-budgeted through a limit wrapper there);
# compile_budget above stays for long-number.
# The checker reads number literals bytewise: 200000 digits each.
awk 'BEGIN {
    for (i = 0; i < 200000; i++) z = z "0"
    printf "fn main() {\n    print(%s7)\n    print(0x%s7)\n    print(1.%s5)\n}\n", z, z, z
}' >longnum.ache
compile_budget longnum.ache longnum.bin 3
timeout 30 env -i PATH=/none ./longnum.bin >"$tmp/actual.out"
printf '7\n7\n1.0\n' | cmp - "$tmp/actual.out"
echo "PASS native long-number compile is not quadratic"
# Runtime split: 80000 pieces over a 480000-byte string, twenty
# rounds. Re-running index_of on the remaining suffix per piece
# (re-measuring it and rebuilding a KMP table each time) took
# about 88s CPU; the single-scan split is well under a second,
# so the same 3s CPU budget separates them.
cat >splitmany.ache <<'EOF'
fn main() {
    let s = repeat("alpha,beta,gamma,delta,", 20000)
    let mut total = 0
    let mut r = 0
    while r < 20 {
        let parts = split(s, ",")
        total += len(parts) + len(join(parts, ";"))
        r += 1
    }
    print(total)
}
EOF
timeout 30 env -i PATH=/none ./N3 build splitmany.ache -o splitmany.bin
status=0
TIMEFORMAT='%U %S'
{ time timeout 120 env -i PATH=/none ./splitmany.bin \
    >"$tmp/actual.out" 2>"$tmp/cpu.err"; } \
    2>"$tmp/cpu.time" || status=$?
cpu=$(awk 'NF == 2 && $1 ~ /^[0-9]+\.[0-9]+$/ && $2 ~ /^[0-9]+\.[0-9]+$/ \
           { print $1 + $2 }' "$tmp/cpu.time")
if [[ $status != 0 || -z $cpu ]]; then
    echo "FAIL native split runtime status $status (CPU '${cpu:-unparsed}')"
    cat "$tmp/cpu.err"
    exit 1
fi
if ! awk -v cpu="$cpu" 'BEGIN { exit !(cpu < 3) }'; then
    echo "FAIL native split runtime took ${cpu}s CPU, budget 3s"
    exit 1
fi
printf '10800020\n' | cmp - "$tmp/actual.out"
echo "PASS native split runtime is not quadratic (${cpu}s CPU, budget 3s)"
# Scoped-arena RSS: 20000 iterations each allocating a 4 KiB
# repeat and resetting must stay near baseline. Without the
# reset this loop peaks around 78 MiB (20000 x 4096 bytes of
# touched arena); with it, one chunk is recycled and the peak
# is baseline plus that chunk. The probe reports its own
# peak_rss_bytes high-water mark (whole KiB on Linux), the
# same quantity ru_maxrss gave the old python3 wait4 wrapper,
# so no python3 is needed and the group never skips. The
# 32 MiB bound sits several-fold above the reset peak and
# several-fold below the leak; a zero or unparsed reading
# fails instead of passing under the bound vacuously.
cat >arenaloop.ache <<'EOF'
fn main() {
    let mut total = 0
    let mut i = 0
    while i < 20000 {
        let m = arena_mark()
        let buf = repeat("x", 4096)
        total += byte_at(buf, 4095)
        arena_reset(m)
        i += 1
    }
    print(total)
    print(peak_rss_bytes() / 1024)
}
EOF
timeout 30 env -i PATH=/none ./N3 build arenaloop.ache -o arenaloop.bin
timeout 30 env -i PATH=/none ./arenaloop.bin >"$tmp/actual.out"
arena_total=$(sed -n '1p' "$tmp/actual.out")
arena_rss=$(sed -n '2p' "$tmp/actual.out")
if [[ $arena_total != 2400000 ]]; then
    echo "FAIL native arena loop total '${arena_total:-unparsed}'"
    exit 1
fi
case $arena_rss in
    ''|*[!0-9]*)
        echo "FAIL native arena loop RSS '${arena_rss:-unparsed}'"
        exit 1
        ;;
esac
if [[ $arena_rss -le 0 || $arena_rss -gt 32768 ]]; then
    echo "FAIL native arena loop RSS ${arena_rss} KiB, budget 32768 KiB"
    exit 1
fi
echo "PASS native arena loop RSS ${arena_rss} KiB (budget 32768 KiB)"
# read_file matches the C backend at any size and on failure:
# a 3 MiB file (past the old 2 MiB native cap) reads whole,
# a missing path and /dev/stdout are "cannot open <path>"
# exit 2, a directory is "cannot read <path>" exit 2, a NUL
# byte is "error: NUL byte in <path>" exit 1, and /dev/stdin
# reads stdin. Each probe is compared against the C
# reference on stdout, stderr and exit status.
awk 'BEGIN { for (i = 0; i < 3000000; i++) printf "x" }' >big.txt
cat >readbig.ache <<'EOF'
fn main() -> int {
    let s = read_file("big.txt")
    print(len(s))
    print(byte_at(s, 2999999))
    let t = read_file("big.txt")
    print(len(t))
    print(len(s))
    return 0
}
EOF
run_probe readbig 0
cat >readmissing.ache <<'EOF'
fn main() -> int { print(read_file("missing.txt")); return 0 }
EOF
run_probe readmissing 2
cat >readdir.ache <<'EOF'
fn main() -> int { print(read_file(".")); return 0 }
EOF
run_probe readdir 2
cat >readdevstdout.ache <<'EOF'
fn main() -> int { print(len(read_file("/dev/stdout"))); return 0 }
EOF
run_probe readdevstdout 2
printf 'a\0b' >nul.txt
cat >readnul.ache <<'EOF'
fn main() -> int { print(len(read_file("nul.txt"))); return 0 }
EOF
run_probe readnul 1
cat >readstdin.ache <<'EOF'
fn main() -> int { print(len(read_file("/dev/stdin"))); return 0 }
EOF
timeout 30 env -i PATH=/none ./N3 build readstdin.ache -o readstdin.bin
"$tmp/seed" build readstdin.ache -o readstdin.ref
printf 'hello stdin' | timeout 30 env -i PATH=/none ./readstdin.bin \
    >"$tmp/actual.out" 2>"$tmp/actual.err"
printf 'hello stdin' | timeout 30 env -i PATH=/none ./readstdin.ref \
    >"$tmp/reference.out" 2>"$tmp/reference.err"
cmp "$tmp/reference.out" "$tmp/actual.out"
cmp "$tmp/reference.err" "$tmp/actual.err"
printf '11\n' | cmp - "$tmp/actual.out"
echo "PASS native read_file matches stage0 reference"

# Source budget: the native read cap matches the seed default
# (4 MiB), endless input rejects cleanly, and env_get/env_has
# work so the mirror mains honor ACHE_MAX_SOURCE_BYTES.
{ printf '//'; head -c 4194278 /dev/zero | tr '\0' x; printf '\nfn main() { print(1) }\n'; } >budget-exact.ache
timeout 30 env -i PATH=/none ./N3 build budget-exact.ache -o budget-exact.bin
timeout 30 env -i PATH=/none ./budget-exact.bin >"$tmp/actual.out"
printf '1\n' | cmp - "$tmp/actual.out"
{ printf '//'; head -c 4194279 /dev/zero | tr '\0' x; printf '\nfn main() { print(1) }\n'; } >budget-over.ache
status=0
timeout 30 env -i PATH=/none ./N3 build budget-over.ache -o budget-over.bin \
    >"$tmp/out" 2>"$tmp/err" || status=$?
[[ $status == 2 && ! -e budget-over.bin ]]
status=0
timeout 30 env -i PATH=/none ./N3 build /dev/zero -o budget-zero.bin \
    >"$tmp/out" 2>"$tmp/err" || status=$?
[[ $status == 2 && ! -e budget-zero.bin ]]
cat >envprobe.ache <<'EOF'
fn main() {
    print(env_has("ACHE_BUDGET_PROBE"))
    print(env_get("ACHE_BUDGET_PROBE"))
    print(env_has("ACHE_BUDGET_ABSENT_XYZ"))
    print(len(env_get("ACHE_BUDGET_ABSENT_XYZ")))
}
EOF
timeout 30 env -i PATH=/none ./N3 build envprobe.ache -o envprobe.bin
timeout 30 env -i PATH=/none ACHE_BUDGET_PROBE=hello ./envprobe.bin >"$tmp/actual.out"
printf '1\nhello\n0\n0\n' | cmp - "$tmp/actual.out"
echo "PASS native source budget and env"

# Path escaping, native-compiled: lex.bin carries esc_path, so a
# crafted filename in its NUL and source-budget diagnostics is
# rendered \xNN, never raw terminal bytes.
timeout 30 env -i PATH=/none ./N3 build lex.ache -o lex.bin
pe_nul=$(printf 'pe-nul\033\007.ache')
printf 'fn main() {}\0' >"$pe_nul"
status=0
timeout 30 env -i PATH=/none ./lex.bin "$pe_nul" >"$tmp/out" 2>"$tmp/err" || status=$?
[[ $status == 1 ]]
grep -Fxq 'error: NUL byte in pe-nul\x1b\x07.ache' "$tmp/err"
pe_big=$(printf 'pe-big\033.ache')
{ printf '//'; head -c 2000 /dev/zero | tr '\0' x; printf '\nfn main() {}\n'; } >"$pe_big"
status=0
timeout 30 env -i PATH=/none ACHE_MAX_SOURCE_BYTES=1024 ./lex.bin "$pe_big" \
    >"$tmp/out" 2>"$tmp/err" || status=$?
[[ $status == 2 ]]
grep -Fxq 'pe-big\x1b.ache: source too large (limit 1024 bytes)' "$tmp/err"
rm -f "$pe_nul" "$pe_big"
echo "PASS native path escaping"
# Bounded deterministic differential fuzz over generated
# native-subset programs: native-compiled output and exit code
# must match the seed build reference, trap stderr aside
# (one generic native line vs the reference's specific message).
# The generator promises subset programs, so a subset rejection
# here is a failure, not a skip. The driver is Ache
# (tests/diff-fuzz.ache, built with N3 like tests/native.ache).
"$PWD/N3" build "$root/tests/diff-fuzz.ache" \
    -o "$tmp/ache-diff-fuzz" \
    || { echo "FAIL tests/diff-fuzz.ache build"; exit 1; }
"$tmp/ache-diff-fuzz" --native "$PWD/N3" "$tmp/seed" "$tmp"
echo "PASS native differential fuzz"
# peak_rss_bytes/cpu_time_ms: postdate the stage0 seed, so no
# seed reference; properties only, since both readings are
# process state. The peak is a high-water mark in whole KiB
# on Linux, so it grows past the 32 MiB array and never
# drops; CPU time advances across a busy loop and never
# goes backwards.
cat >resource.ache <<'EOF'
fn main() {
    let rss0 = peak_rss_bytes()
    let cpu0 = cpu_time_ms()
    print(rss0 > 0)
    print(rss0 % 1024 == 0)
    print(cpu0 >= 0)
    let mut xs = [0]
    let mut i = 0
    while i < 4000000 {
        push(xs, i)
        i += 1
    }
    let rss1 = peak_rss_bytes()
    print(rss1 >= rss0 + 16000000)
    print(peak_rss_bytes() >= rss1)
    let mut total = 0
    let mut j = 0
    while j < 20000000 {
        total += j % 7
        j += 1
    }
    print(total > 0)
    print(cpu_time_ms() > cpu0)
    let cpu1 = cpu_time_ms()
    print(cpu_time_ms() >= cpu1)
}
EOF
timeout 30 env -i PATH=/none ./N3 build resource.ache -o resource.bin
status=0
timeout 30 env -i PATH=/none ./resource.bin \
    >"$tmp/actual.out" 2>"$tmp/actual.err" || status=$?
[[ $status == 0 && ! -s "$tmp/actual.err" ]]
printf '1\n1\n1\n1\n1\n1\n1\n1\n' >"$tmp/expected.out"
cmp "$tmp/expected.out" "$tmp/actual.out"
for src in 'fn main() { print(peak_rss_bytes(1)) }' \
           'fn main() { print(cpu_time_ms(1)) }' \
           'fn peak_rss_bytes() -> int { return 1 } fn main() { print(1) }' \
           'fn main() { let cpu_time_ms = 1; print(cpu_time_ms) }'; do
    printf '%s\n' "$src" >resource-reject.ache
    status=0
    timeout 30 env -i PATH=/none ./N3 build resource-reject.ache \
        -o resource-reject.bin >"$tmp/out" 2>"$tmp/err" || status=$?
    [[ $status == 1 && ! -e resource-reject.bin ]]
done
echo "PASS native peak_rss_bytes and cpu_time_ms"
# The stdin reader state lives in permanent storage: buffered
# input survives a reset between read_line calls.
cat >arenastdin.ache <<'EOF'
fn main() {
    let m = arena_mark()
    let a = read_line()
    print(a)
    arena_reset(m)
    let b = read_line()
    print(b)
    let m2 = arena_mark()
    let c = read_line()
    print(c)
    arena_reset(m2)
    print(read_line())
}
EOF
timeout 30 env -i PATH=/none ./N3 build arenastdin.ache -o arenastdin.bin
"$tmp/seed" build arenastdin.ache -o arenastdin.ref
printf 'one\ntwo\nthree\nfour\n' >"$tmp/arena.in"
timeout 30 env -i PATH=/none ./arenastdin.bin \
    <"$tmp/arena.in" >"$tmp/actual.out" 2>"$tmp/actual.err"
timeout 30 env -i PATH=/none ./arenastdin.ref \
    <"$tmp/arena.in" >"$tmp/reference.out" 2>"$tmp/reference.err"
cmp "$tmp/reference.out" "$tmp/actual.out"
cmp "$tmp/reference.err" "$tmp/actual.err"
# read_line keeps the trailing newline and print adds another,
# so each echoed line is followed by a blank line.
printf 'one\n\ntwo\n\nthree\n\nfour\n\n' | cmp - "$tmp/actual.out"
echo "PASS native arena reset keeps stdin state"
# Finish semantics: SIGPIPE/SIGXFSZ are ignored and a failed
# print/eprint never traps or stops the program; it surfaces
# only when main or exit() ends with a low byte of 0, as exit 2
# plus "stdout: write failed: <strerror>" for stdout (silent
# for stderr), while a nonzero low byte is kept as-is with no
# message. Each probe runs differentially against stage0 with
# stdout or stderr on /dev/full or closed, and stdout on a
# file under a 1024-byte size limit. The closed-pipe half
# (stdout/stderr on a pipe with no reader) lives in
# tests/native.ache, through proc_run flag bits 3/4.
fin_build() {
    timeout 30 env -i PATH=/none ./N3 build "$1.ache" -o "$1.bin"
    "$tmp/seed" build "$1.ache" -o "$1.ref"
}
cat >fin-small.ache <<'EOF'
fn main() { print("hello") }
EOF
cat >fin-big.ache <<'EOF'
fn main() {
    let mut s = "0123456789"
    while len(s) < 80000 { s += s }
    print(s)
}
EOF
cat >fin-many.ache <<'EOF'
fn main() {
    let mut s = "0123456789"
    while len(s) < 1000 { s += s }
    let mut i = 0
    while i < 60 { print(s); i += 1 }
}
EOF
cat >fin-boundary-in.ache <<'EOF'
fn main() {
    let mut s = "x"
    while len(s) < 4095 { s += s }
    print(slice(s, 0, 4095))
}
EOF
cat >fin-boundary-over.ache <<'EOF'
fn main() {
    let mut s = "x"
    while len(s) < 4096 { s += s }
    print(slice(s, 0, 4096))
}
EOF
cat >fin-both.ache <<'EOF'
fn main() { print("hello"); eprint("oops") }
EOF
cat >fin-pep.ache <<'EOF'
fn main() { print("hello"); eprint("oops"); print("again") }
EOF
cat >fin-cont.ache <<'EOF'
fn main() {
    print("hello")
    let ok = write_file("fin-marker.txt", "ran")
    print(ok)
}
EOF
cat >fin-econt.ache <<'EOF'
fn main() {
    eprint("oops")
    let ok = write_file("fin-marker.txt", "ran")
}
EOF
cat >fin-esmall.ache <<'EOF'
fn main() { eprint("oops") }
EOF
cat >fin-noprint.ache <<'EOF'
fn main() { }
EOF
cat >fin-exit0.ache <<'EOF'
fn main() { print("hello"); exit(0) }
EOF
cat >fin-exit256.ache <<'EOF'
fn main() { print("hello"); exit(256) }
EOF
cat >fin-exit3.ache <<'EOF'
fn main() { print("hello"); exit(3) }
EOF
cat >fin-ret256.ache <<'EOF'
fn main() -> int { print("hello"); return 256 }
EOF
cat >fin-ret3.ache <<'EOF'
fn main() -> int { print("hello"); return 3 }
EOF
cat >fin-readline.ache <<'EOF'
fn main() { print("prompt"); let s = read_line() }
EOF
for name in fin-small fin-big fin-many fin-boundary-in \
            fin-boundary-over fin-both fin-pep fin-cont \
            fin-econt fin-esmall fin-noprint fin-exit0 \
            fin-exit256 fin-exit3 fin-ret256 fin-ret3 \
            fin-readline; do
    fin_build "$name"
done
fin_run() {
    local bin=$1
    local mode=$2
    rm -f fin-marker.txt
    fin_status=0
    case $mode in
    full)
        timeout 30 env -i PATH=/none "$bin" </dev/null \
            >/dev/full 2>"$tmp/fin.err" || fin_status=$?
        : >"$tmp/fin.out"
        ;;
    efull)
        timeout 30 env -i PATH=/none "$bin" </dev/null \
            >"$tmp/fin.out" 2>/dev/full || fin_status=$?
        : >"$tmp/fin.err"
        ;;
    closedout)
        timeout 30 env -i PATH=/none "$bin" </dev/null \
            1>&- 2>"$tmp/fin.err" || fin_status=$?
        : >"$tmp/fin.out"
        ;;
    closederr)
        timeout 30 env -i PATH=/none "$bin" </dev/null \
            >"$tmp/fin.out" 2>&- || fin_status=$?
        : >"$tmp/fin.err"
        ;;
    fsize)
        timeout 30 env -i PATH=/none "$fin_python" \
            "$tmp/fin-drive.py" "$bin" "$mode" \
            "$tmp/fin.out" "$tmp/fin.err" "$tmp/fin.limited" \
            || fin_status=$?
        ;;
    esac
    fin_marker=0
    if [[ -e fin-marker.txt ]]; then fin_marker=1; fi
}
fin_case() {
    local name=$1
    local mode=$2
    fin_run "./$name.ref" "$mode"
    local ref_status=$fin_status
    local ref_marker=$fin_marker
    cp "$tmp/fin.out" "$tmp/fin-ref.out"
    cp "$tmp/fin.err" "$tmp/fin-ref.err"
    if [[ $mode == fsize ]]; then
        cp "$tmp/fin.limited" "$tmp/fin-ref.limited"
    fi
    fin_run "./$name.bin" "$mode"
    [[ $fin_status == "$ref_status" && $fin_marker == "$ref_marker" ]]
    cmp "$tmp/fin-ref.out" "$tmp/fin.out"
    cmp "$tmp/fin-ref.err" "$tmp/fin.err"
    if [[ $mode == fsize ]]; then
        cmp "$tmp/fin-ref.limited" "$tmp/fin.limited"
    fi
}
for name in fin-small fin-big fin-many fin-boundary-in \
            fin-boundary-over fin-both fin-pep fin-cont \
            fin-exit0 fin-exit256 fin-exit3 fin-ret256 \
            fin-ret3 fin-noprint fin-readline; do
    fin_case "$name" full
    fin_case "$name" closedout
done
for name in fin-esmall fin-econt fin-both fin-pep fin-noprint; do
    fin_case "$name" efull
    fin_case "$name" closederr
done
fin_run ./fin-small.bin full
[[ $fin_status == 2 ]]
printf 'stdout: write failed: No space left on device\n' \
    | cmp - "$tmp/fin.err"
fin_run ./fin-big.bin full
[[ $fin_status == 2 ]]
printf 'stdout: write failed: Input/output error\n' \
    | cmp - "$tmp/fin.err"
fin_run ./fin-small.bin closedout
[[ $fin_status == 2 ]]
printf 'stdout: write failed: Bad file descriptor\n' \
    | cmp - "$tmp/fin.err"
fin_run ./fin-exit3.bin full
[[ $fin_status == 3 && ! -s "$tmp/fin.err" ]]
fin_run ./fin-cont.bin full
[[ $fin_status == 2 && $fin_marker == 1 ]]
echo "PASS native finish semantics on /dev/full and closed fds"
if command -v python3 >/dev/null; then
    fin_python=$(command -v python3)
    cat >"$tmp/fin-drive.py" <<'PYEOF'
import resource, subprocess, sys
prog, mode, out_path, err_path, limited_path = sys.argv[1:6]
def limit():
    resource.setrlimit(resource.RLIMIT_FSIZE, (1024, 1024))
with open(limited_path, "wb") as sink, \
        open(err_path, "wb") as err:
    p = subprocess.run([prog], stdin=subprocess.DEVNULL,
                       stdout=sink, stderr=err,
                       preexec_fn=limit)
open(out_path, "wb").close()
sys.exit(128 - p.returncode if p.returncode < 0
         else p.returncode)
PYEOF
    for name in fin-small fin-big fin-many fin-cont; do
        fin_case "$name" fsize
    done
    echo "PASS native finish semantics on size limit"
else
    echo "SKIP native finish semantics on size limit (python3 not found)"
fi
# A for-range loop past the register scan budget must not
# take a callee-saved limit register: no push placeholder was
# reserved for this frame, so patching one in would overwrite
# the first body instruction and the early return's leave.
# The loop keeps its frame-slot limit and both paths agree
# with the stage0 reference.
awk 'BEGIN {
    print "fn f() -> int {"
    print "    let mut s = 0"
    for (i = 0; i < 6000; i++) printf "    let a%d = %d + 1\n", i, i % 100
    print "    if s == 0 { return 111 }"
    print "    for j in 0..10 { s += j }"
    print "    return s"
    print "}"
    print "fn main() { print(f()) }"
}' >bigfor.ache
run_probe bigfor 0
echo "PASS native for-range past scan budget keeps slot limit"
# proc_run: N3-only (stage0 does not know the builtin), so no
# seed reference; the probe prints every result and the shell
# compares the whole transcript. Children are /bin/sh and
# friends spelled absolutely, plus one PATH search through
# the child environment.
mkdir proc-run proc-run/proc-sub
cat >proc-run.ache <<'EOF'
fn run(argv: [string]) -> int {
    return proc_run(argv, "", "", "", "", [], 0, 0)
}
fn main() {
    print(run(["/bin/true"]))
    print(run(["/bin/false"]))
    print(run(["/bin/sh", "-c", "exit 127"]))
    print(run(["/no/such/program"]))
    print(run(["definitely-not-a-program-xyz"]))
    print(run([]))
    print(proc_run(["/bin/sh", "-c", "echo out; echo err >&2"],
                   "", "both.txt", "both.txt", "", [], 0, 0))
    print(trim(read_file("both.txt")) == "out\nerr")
    print(proc_run(["/bin/sh", "-c", "echo O; echo E >&2"],
                   "", "o.txt", "e.txt", "", [], 0, 0))
    print(trim(read_file("o.txt")) == "O")
    print(trim(read_file("e.txt")) == "E")
    print(write_file("in.txt", "hello-stdin"))
    print(proc_run(["/bin/cat"], "in.txt", "cat.txt", "", "",
                   [], 0, 0))
    print(read_file("cat.txt") == "hello-stdin")
    print(proc_run(["/bin/true"], "missing-in.txt", "", "", "",
                   [], 0, 0))
    print(env_set("ACHE_PROC_T", "outer"))
    print(proc_run(["/bin/sh", "-c",
                    "echo $ACHE_PROC_T-$ACHE_PROC_U"],
                   "", "env.txt", "", "",
                   ["ACHE_PROC_T=inner", "ACHE_PROC_U=up"], 0, 0))
    print(trim(read_file("env.txt")) == "inner-up")
    print(proc_run(["/bin/sh", "-c", "echo [$ACHE_PROC_T]"],
                   "", "env2.txt", "", "", ["ACHE_PROC_T"], 0, 0))
    print(trim(read_file("env2.txt")) == "[]")
    print(proc_run(["/usr/bin/env"], "", "env3.txt", "", "",
                   ["ACHE_ONLY=1"], 0, 1))
    print(trim(read_file("env3.txt")) == "ACHE_ONLY=1")
    print(proc_run(["/usr/bin/env"], "", "env5.txt", "", "",
                   ["A" + chr(1) + "B=v"], 0, 1))
    print(trim(read_file("env5.txt")) == "A" + chr(1) + "B=v")
    print(env_unset("ACHE_PROC_OUTER"))
    print(proc_run(["/bin/sh", "-c", "echo [$ACHE_PROC_OUTER]"],
                   "", "env4.txt", "", "", [], 0, 0))
    print(trim(read_file("env4.txt")) == "[]")
    print(proc_run(["/bin/pwd"], "", "pwd.txt", "", "proc-sub",
                   [], 0, 0))
    print(ends_with(trim(read_file("pwd.txt")), "/proc-sub"))
    print(file_exists("proc-sub/pwd.txt"))
    print(proc_run(["/bin/true"], "", "", "", "no-such-dir-xyz",
                   [], 0, 0))
    print(proc_run(["sh", "-c", "echo via-path"], "", "path.txt",
                   "", "", ["PATH=/nonexistent:/bin"], 0, 0))
    print(trim(read_file("path.txt")) == "via-path")
    print(proc_run(["sh", "-c", "echo nope"], "", "path2.txt",
                   "", "", ["PATH=/nonexistent"], 0, 0))
    print(proc_run(["sh", "-c", "echo nope"], "", "path3.txt",
                   "", "", ["PATH=::"], 0, 0))
    print(proc_run(["/bin/echo", "a;rm -rf / $(whoami) `id` *"],
                   "", "meta.txt", "", "", [], 0, 0))
    print(trim(read_file("meta.txt")) ==
          "a;rm -rf / $(whoami) `id` *")
    print(proc_run(["/bin/sleep", "5"], "", "", "", "", [],
                   150, 0))
    print(proc_run(["/bin/sh", "-c", "kill -TERM $$"], "", "",
                   "", "", [], 0, 0))
    print(proc_run(["/bin/echo", "gone"], "", "/dev/null", "",
                   "", [], 0, 0))
    print(proc_run(["/bin/echo", "first"], "", "app.txt", "",
                   "", [], 0, 0))
    print(proc_run(["/bin/echo", "second"], "", "app.txt", "",
                   "", [], 0, 2))
    print(trim(read_file("app.txt")) == "first\nsecond")
    print(write_file("noexec.sh", "echo hi\n"))
    print(proc_run(["./noexec.sh"], "", "", "", "", [], 0, 0))
    print(proc_run(["noexec.sh"], "", "", "", "",
                   ["PATH=."], 0, 0))
    let mut big = ["/bin/true"]
    let mut i = 0
    while i < 1100 { push(big, "x"); i += 1 }
    print(proc_run(big, "", "", "", "", [], 0, 0))
    print(proc_run(["/bin/true"], "", "", "", "", ["=bad"],
                   0, 0))
    print(proc_run(["/bin/true"], "", "", "", "", [], -5, 0))
}
EOF
timeout 30 env -i PATH=/none ./N3 build proc-run.ache -o proc-run.bin
cp proc-run.bin proc-run/prog
status=0
(cd proc-run && timeout 30 env ACHE_PROC_OUTER=fromenv ./prog) \
    >"$tmp/actual.out" 2>"$tmp/actual.err" || status=$?
[[ $status == 0 && ! -s "$tmp/actual.err" ]]
cat >"$tmp/expected.out" <<'EOF'
0
1
127
127
127
127
0
1
0
1
1
1
0
1
127
1
0
1
0
1
0
1
0
1
1
0
1
0
1
0
127
0
1
127
127
0
1
124
143
0
0
0
1
1
126
126
-1
-1
-1
EOF
cmp "$tmp/expected.out" "$tmp/actual.out"
for src in 'fn main() { print(proc_run(["/bin/true"])) }' \
           'fn main() { print(proc_run("/bin/true", "", "", "", "", [], 0, 0)) }' \
           'fn proc_run(a: [string]) -> int { return 0 } fn main() { print(1) }' \
           'fn main() { let m = arena_mark(); print(proc_run(["/bin/true"], "", "", "", "", [], 0, 0)); arena_reset(m) }'; do
    printf '%s\n' "$src" >proc-reject.ache
    status=0
    timeout 30 env -i PATH=/none ./N3 build proc-reject.ache \
        -o proc-reject.bin >"$tmp/out" 2>"$tmp/err" || status=$?
    [[ $status == 1 && ! -e proc-reject.bin ]]
done
echo "PASS native proc_run"
# umask_set: N3-only (stage0 does not know the builtin), so no
# seed reference; the probe pins the mask itself first, then
# prints every previous mask and the resulting file and
# directory modes, and the shell compares the transcript.
mkdir umask-probe
cat >umask-probe.ache <<'EOF'
fn main() {
    print(umask_set(18) >= 0)
    print(umask_set(63))
    print(write_file("a.txt", "x"))
    print(file_mode("a.txt"))
    print(umask_set(0))
    print(write_file("b.txt", "x"))
    print(file_mode("b.txt"))
    print(umask_set(18))
    print(mkdir("d"))
    print(file_mode("d"))
    print(umask_set(511))
    print(umask_set(18))
}
EOF
timeout 30 env -i PATH=/none ./N3 build umask-probe.ache -o umask-probe.bin
cp umask-probe.bin umask-probe/prog
status=0
(cd umask-probe && timeout 30 env -i PATH=/none ./prog) \
    >"$tmp/actual.out" 2>"$tmp/actual.err" || status=$?
[[ $status == 0 && ! -s "$tmp/actual.err" ]]
printf '1\n18\n1\n384\n63\n1\n438\n0\n1\n493\n18\n511\n' \
    | cmp - "$tmp/actual.out"
[[ $(stat -c %a umask-probe/a.txt) == 600 ]]
[[ $(stat -c %a umask-probe/b.txt) == 666 ]]
[[ $(stat -c %a umask-probe/d) == 755 ]]
echo "PASS native umask_set file mode"
# A mask outside 0..511 traps with exit 1 and the exact
# message, before the syscall; arity, argument type and the
# reserved name reject in the checker.
for expr in 'umask_set(512)' 'umask_set(-1)'; do
    printf 'fn main() { print(%s) }\n' "$expr" >umask-bad.ache
    timeout 30 env -i PATH=/none ./N3 build umask-bad.ache -o umask-bad.bin
    status=0
    timeout 30 env -i PATH=/none ./umask-bad.bin \
        >"$tmp/actual.out" 2>"$tmp/actual.err" || status=$?
    [[ $status == 1 && ! -s "$tmp/actual.out" ]]
    printf 'umask_set: mask out of range\n' | cmp - "$tmp/actual.err"
done
for src in 'fn main() { print(umask_set()) }' \
           'fn main() { print(umask_set(1, 2)) }' \
           'fn main() { print(umask_set("x")) }' \
           'fn umask_set(x: int) -> int { return x } fn main() { print(1) }'; do
    printf '%s\n' "$src" >umask-reject.ache
    status=0
    timeout 30 env -i PATH=/none ./N3 build umask-reject.ache \
        -o umask-reject.bin >"$tmp/out" 2>"$tmp/err" || status=$?
    [[ $status == 1 && ! -e umask-reject.bin ]]
    grep -qF "umask_set" "$tmp/err"
done
echo "PASS native umask_set trap and rejections"
# symlink_create/fifo_create: N3-only (stage0 does not know
# the builtins), so no seed reference; the probe pins the
# dangling-target success and every no-silent-success
# failure (existing path of each kind, empty target or
# path, missing parent), and the shell checks the links
# and the fifo that landed on disk.
mkdir link-probe
cat >link-probe.ache <<'EOF'
fn main() {
    print(write_file("a.txt", "hi\n"))
    print(symlink_create("a.txt", "link_file"))
    print(symlink_create("nope", "broken"))
    print(symlink_create("a.txt", "link_file"))
    print(symlink_create("", "empty_target"))
    print(symlink_create("a.txt", ""))
    print(symlink_create("a.txt", "no/dir/link"))
    print(is_symlink("link_file"))
    print(is_symlink("broken"))
    print(file_exists("broken"))
    print(read_file("link_file"))
    print(fifo_create("pipe"))
    print(fifo_create("pipe"))
    print(fifo_create(""))
    print(fifo_create("no/dir/pipe"))
    print(is_file("pipe"))
    print(file_exists("pipe"))
    print(symlink_create("x", "pipe"))
    print(fifo_create("link_file"))
    print(fifo_create("a.txt"))
}
EOF
timeout 30 env -i PATH=/none ./N3 build link-probe.ache -o link-probe.bin
cp link-probe.bin link-probe/prog
status=0
(cd link-probe && timeout 30 env -i PATH=/none ./prog) \
    >"$tmp/actual.out" 2>"$tmp/actual.err" || status=$?
[[ $status == 0 && ! -s "$tmp/actual.err" ]]
printf '1\n1\n1\n0\n0\n0\n0\n1\n1\n0\nhi\n\n1\n0\n0\n0\n0\n1\n0\n0\n0\n' \
    | cmp - "$tmp/actual.out"
[[ -L link-probe/link_file && -L link-probe/broken ]]
[[ $(readlink link-probe/link_file) == a.txt ]]
[[ $(readlink link-probe/broken) == nope ]]
[[ -p link-probe/pipe && ! -e link-probe/empty_target ]]
for src in 'fn main() { print(symlink_create("a")) }' \
           'fn main() { print(symlink_create("a", 1)) }' \
           'fn main() { print(fifo_create()) }' \
           'fn main() { print(fifo_create(1)) }' \
           'fn symlink_create(a: string, b: string) -> bool { return true } fn main() { print(1) }' \
           'fn fifo_create(a: string) -> bool { return true } fn main() { print(1) }'; do
    printf '%s\n' "$src" >link-reject.ache
    status=0
    timeout 30 env -i PATH=/none ./N3 build link-reject.ache \
        -o link-reject.bin >"$tmp/out" 2>"$tmp/err" || status=$?
    [[ $status == 1 && ! -e link-reject.bin ]]
done
echo "PASS native symlink_create/fifo_create"
# Mutating builtins and index assignment through a field chain:
# the checker accepts a mutable root with fields between it and
# the array or map, and mutation goes through the stable header
# pointer, so no writeback into the field is needed. The last
# case pins capture semantics: the header is taken before the
# right side runs, so a right side that replaces the field keeps
# its replacement and the store lands in the detached header,
# matching plain identifier index assignment.
cat >field-mut.ache <<'EOF'
struct Bag { xs: [int], ss: [string], m: map[string,int] }
struct Outer { bag: Bag }
let mut g = Bag([3, 1], ["b"], map_new())
fn swap_in() -> int {
    g.xs = [7, 7]
    return 9
}
fn main() {
    let mut p = Outer(Bag([3, 1, 2], ["b", "a"], map_new()))
    p.bag.xs[0] = 9
    print(p.bag.xs[0])
    p.bag.xs[1] += 10
    print(p.bag.xs[1])
    sort(p.bag.xs)
    print(p.bag.xs[0])
    print(p.bag.xs[2])
    sort_strings(p.bag.ss)
    print(p.bag.ss[0])
    reverse(p.bag.xs)
    print(p.bag.xs[0])
    print(pop(p.bag.xs))
    insert(p.bag.xs, 0, 7)
    print(p.bag.xs[0])
    print(remove_at(p.bag.xs, 0))
    swap(p.bag.xs, 0, 1)
    print(p.bag.xs[0])
    truncate(p.bag.xs, 1)
    print(len(p.bag.xs))
    clear(p.bag.xs)
    print(len(p.bag.xs))
    map_set(p.bag.m, "k", 5)
    print(map_remove(p.bag.m, "k"))
    print(map_len(p.bag.m))
    g.xs[0] = 8
    sort(g.xs)
    print(g.xs[0])
    print(g.xs[1])
    g.xs[0] = swap_in()
    print(g.xs[0])
    print(g.xs[1])
}
EOF
timeout 30 env -i PATH=/none ./N3 build field-mut.ache -o field-mut.bin
timeout 30 env -i PATH=/none ./field-mut.bin >"$tmp/actual.out"
printf '9\n11\n2\n11\na\n11\n2\n7\n7\n9\n1\n0\n1\n0\n1\n8\n7\n7\n' \
    | cmp - "$tmp/actual.out"
echo "PASS native field-chain mutation"
# Full compiler sources: each standalone tool builds natively
# and matches the C seed on stdout, stderr and exit status.
# lower.ache and cli.ache are not complete programs; they are
# compiled as part of native.ache, which the fixed point covers.
for tool in lex parse check emit elf; do
    timeout 30 env -i PATH=/none ./N3 build "$tool.ache" -o "$tool.native.bin"
    "$tmp/seed" build "$tool.ache" -o "$tool.seed.bin"
done
for src in lex.ache parse.ache check.ache emit.ache elf.ache native.ache \
           hello.ache; do
    for tool in lex parse check; do
        nrc=0; rrc=0
        timeout 30 env -i PATH=/none "./$tool.native.bin" "$src" \
            >"$tmp/actual.out" 2>"$tmp/actual.err" || nrc=$?
        timeout 30 env -i PATH=/none "./$tool.seed.bin" "$src" \
            >"$tmp/reference.out" 2>"$tmp/reference.err" || rrc=$?
        [[ $nrc == "$rrc" ]]
        cmp "$tmp/reference.out" "$tmp/actual.out"
        cmp "$tmp/reference.err" "$tmp/actual.err"
    done
    nrc=0; rrc=0
    timeout 30 env -i PATH=/none ./emit.native.bin "$src" \
        >"$tmp/actual.out" 2>"$tmp/actual.err" || nrc=$?
    timeout 30 env -i PATH=/none ./emit.seed.bin "$src" \
        >"$tmp/reference.out" 2>"$tmp/reference.err" || rrc=$?
    [[ $nrc == "$rrc" ]]
    cmp "$tmp/reference.out" "$tmp/actual.out"
    cmp "$tmp/reference.err" "$tmp/actual.err"
done
timeout 30 env -i PATH=/none ./elf.native.bin elf-native.demo
timeout 30 env -i PATH=/none ./elf.seed.bin elf-seed.demo
cmp elf-native.demo elf-seed.demo
# Incomplete compiler fragments stay rejected: rc 1, empty
# stdout, no output file.
for frag in lower.ache cli.ache module.ache driver.ache; do
    status=0
    timeout 30 env -i PATH=/none ./N3 build "$frag" -o "$frag.bin" \
        >"$tmp/actual.out" 2>"$tmp/actual.err" || status=$?
    [[ $status == 1 && ! -s "$tmp/actual.out" && ! -e "$frag.bin" ]]
done
echo "PASS native compiler sources match seed"
pass_manifest_runtime "$root" tests/native.sh \
    "$PASS_MANIFEST_LOG" || exit 1
echo "ALL NATIVE TESTS PASS"
