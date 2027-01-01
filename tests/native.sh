#!/usr/bin/env bash
# Native subset bootstrap: parser + encoder + lower, assembled by
# markers, must rebuild itself byte for byte without a C toolchain
# after the first generation. Linux x86-64 only.
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
root=$PWD
if [[ $(uname -s) != Linux || $(uname -m) != x86_64 ]]; then
    echo "SKIP native: Linux x86-64 required"
    exit 0
fi
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
w=$tmp/work
mkdir "$w"
{
    awk '/^fn main\(\)/{exit} {print}' compiler/parse.ache
    awk '/^let mut bytes/{on=1} /^\/\/ ---- the demo program/{on=0} on' compiler/elf.ache
    awk '/^\/\/ ---- ELF writer/{on=1} /^fn main\(\)/{on=0} on' compiler/elf.ache
    cat compiler/native/lower.ache
} >"$w/native.ache"
cp compiler/lex.ache compiler/parse.ache compiler/check.ache \
   compiler/emit.ache compiler/elf.ache examples/*.ache "$w/"
cc -O2 seed/ache.c -o "$tmp/seed"
"$tmp/seed" check "$w/native.ache"
"$tmp/seed" emit-c "$w/native.ache" >"$tmp/N0.c"
cc -O1 "$tmp/N0.c" -o "$tmp/N0"
cd "$w"
"$tmp/N0" native.ache N1
chmod 700 N1
timeout 30 env -i PATH=/none ./N1 native.ache N2
timeout 30 env -i PATH=/none ./N2 native.ache N3
cmp N1 N2
cmp N2 N3
echo "PASS native fixed point: three identical generations"
# Differential: native lex/parse against the seed.
for op in lex parse; do
    timeout 30 env -i PATH=/none ./N3 "$op.ache" "$op.bin"
    for f in lex.ache parse.ache check.ache emit.ache elf.ache native.ache \
             arrays.ache enums.ache fib.ache globals.ache hello.ache \
             io.ache maps.ache match.ache strings.ache structs.ache types.ache; do
        "$tmp/seed" "$op" "$f" >"$tmp/reference.out"
        timeout 30 env -i PATH=/none "./$op.bin" "$f" >"$tmp/actual.out"
        cmp "$tmp/reference.out" "$tmp/actual.out"
    done
done
echo "PASS native lex/parse differential against seed"
cat >recur.ache <<'EOF'
fn fib(n: int) -> int {
    if n < 2 { return n }
    return fib(n - 1) + fib(n - 2)
}
fn main() -> int {
    print(fib(20))
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 recur.ache recur.bin
timeout 30 env -i PATH=/none ./recur.bin >"$tmp/actual.out"
printf '6765\n' | cmp - "$tmp/actual.out"
timeout 30 env -i PATH=/none ./N3 arrays.ache arrays.bin
timeout 30 env -i PATH=/none ./arrays.bin >"$tmp/actual.out"
cmp "$tmp/actual.out" "$root/tests/arrays.expected"
echo "PASS native recursion and arrays"
# Selective runtime emission: a product carries only the rt
# helpers it reaches, closed over helper-to-helper calls. File
# size cannot show this for small programs (the data page pads
# every product to 4104 bytes), so assert on the RX segment's
# p_filesz, the first program header's size field. Before
# selective emission recur's RX segment was 3079 bytes and
# hello's 2825; the bounds below sit between those and the
# selective sizes with margin on both sides.
rx_size() {
    local phoff
    phoff=$(od -An -tu8 -j 32 -N 8 "$1" | tr -d ' ')
    od -An -tu8 -j $((phoff + 32)) -N 8 "$1" | tr -d ' '
}
cat >hello-small.ache <<'EOF'
fn main() -> int { print("hi") return 0 }
EOF
timeout 30 env -i PATH=/none ./N3 hello-small.ache hello-small.bin
timeout 30 env -i PATH=/none ./hello-small.bin >"$tmp/actual.out"
printf 'hi\n' | cmp - "$tmp/actual.out"
[[ $(rx_size recur.bin) -lt 2000 ]]
[[ $(rx_size hello-small.bin) -lt 1200 ]]
# File size only moves at page crossings: a 1500-byte literal
# plus the full runtime spills to a second page (8200 bytes
# before selective emission); with only print retained it
# fits one page again.
awk 'BEGIN { printf "fn main() -> int { print(\""; for (i = 0; i < 1500; i++) printf "a"; print "\") return 0 }" }' >biglit.ache
timeout 30 env -i PATH=/none ./N3 biglit.ache biglit.bin
timeout 30 env -i PATH=/none ./biglit.bin >"$tmp/actual.out"
[[ $(wc -c <"$tmp/actual.out") == 1501 ]]
[[ $(wc -c <biglit.bin) == 4104 ]]
echo "PASS native selective runtime sizes"
# Closure probes: each program reaches a helper only through
# another helper, so a missing dependency edge either fails
# the compile (undefined label) or breaks the run.
cat >closure.ache <<'EOF'
fn main() -> int {
    if contains("hello", "ell") { print("contains") }
    let parts = ["a", "b"]
    print(join(parts, ""))
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 closure.ache closure.bin
timeout 30 env -i PATH=/none ./closure.bin >"$tmp/actual.out"
printf 'contains\nab\n' | cmp - "$tmp/actual.out"
# Trap-only paths, print-free so print cannot pull the trap
# stub in through its own edge: arg marks the stub directly
# and div reaches it by closure alone. The index probe's
# array construction already reaches the stub through alloc,
# so it checks the trap runs, not the index edge itself.
for probe in index arg div; do
    case $probe in
        index) body='let a = [1] return a[5]' ;;
        arg) body='let s = arg(9) return 0' ;;
        div) body='return 1 / 0' ;;
    esac
    printf 'fn main() -> int { %s return 0 }\n' "$body" >trap-$probe.ache
    timeout 30 env -i PATH=/none ./N3 trap-$probe.ache trap-$probe.bin
    status=0
    timeout 30 env -i PATH=/none ./trap-$probe.bin \
        >"$tmp/out" 2>"$tmp/err" || status=$?
    [[ $status != 0 ]]
    grep -Fq 'native runtime' "$tmp/err"
done
echo "PASS native selective runtime closure"
# A program that reaches every helper keeps the whole runtime:
# its RX segment stays large, guarding against over-pruning.
cat >everything.ache <<'EOF'
fn main() -> int {
    let mut a = [10, 20, 30]
    push(a, 40)
    print(a[0] + a[3])
    print(len(a))
    let s = "hello" + " world"
    print(s)
    print(len(s))
    if s == "hello world" { print("eq") }
    print(str(42))
    print(slice(s, 0, 5))
    print(byte_at(s, 1))
    print(chr(65))
    print(17 / 5)
    print(17 % 5)
    print(1 << 4)
    print(256 >> 4)
    if is_digit(53) { print("digit") }
    if contains(s, "wor") { print("contains") }
    let parts = split("", ",")
    push(parts, "x")
    push(parts, "y")
    print(join(parts, ""))
    print(arg_count())
    print(arg(0))
    print(read_file("everything-input.txt"))
    let mut out = [72, 105, 10]
    if write_bytes("everything-out.bin", out) { print("wrote") }
    if make_executable("everything-out.bin") { print("chmod") }
    eprint("to stderr")
    return 0
}
EOF
printf 'file-content' >everything-input.txt
timeout 30 env -i PATH=/none ./N3 everything.ache everything.bin
timeout 30 env -i PATH=/none ./everything.bin >"$tmp/actual.out" 2>"$tmp/err"
grep -Fxq 'xy' "$tmp/actual.out"
grep -Fxq 'file-content' "$tmp/actual.out"
grep -Fxq 'to stderr' "$tmp/err"
[[ $(rx_size everything.bin) -gt 4000 ]]
echo "PASS native everything program keeps full runtime"
# An index assignment resolves its element after the right side
# runs (a push there may move the buffer), and main's int return
# is the process exit code.
cat >grow.ache <<'EOF'
let mut a = [1]
fn grow() -> int {
    let mut i = 0
    while i < 100 { push(a, i) i += 1 }
    return 99
}
fn main() -> int {
    a[0] = grow()
    print(a[0])
    return 3
}
EOF
timeout 30 env -i PATH=/none ./N3 grow.ache grow.bin
status=0
timeout 30 env -i PATH=/none ./grow.bin >"$tmp/actual.out" || status=$?
[[ $status == 3 ]]
printf '99\n' | cmp - "$tmp/actual.out"
echo "PASS native index assignment after growth and main exit code"
# Known subset limits must reject cleanly: rc 1, no output file.
for f in check emit fib; do
    status=0
    timeout 30 env -i PATH=/none ./N3 "$f.ache" "$f.unsupported" \
        >"$tmp/out" 2>"$tmp/err" || status=$?
    [[ $status == 1 && ! -e "$f.unsupported" && ! -s "$tmp/out" ]]
    if [[ $f == fib ]]; then
        grep -Fxq 'native subset: expression float at line 21' "$tmp/err"
    else
        grep -Fxq 'native subset: unsupported function map_new' "$tmp/err"
    fi
done
echo "PASS native subset rejections"
# Quadratic regressions. A wall-clock timeout alone cannot lock
# these out: on a loaded machine wall time inflates roughly tenfold
# while the linear compile needs well under a second of CPU, so a
# timeout generous enough for loaded CI would also let a quadratic
# compile through on a quiet machine. Budget user CPU instead
# (immune to scheduling load), with the usual 30s wall timeout as a
# backstop. The sizes below put the old quadratic paths at tens of
# seconds of CPU and the linear paths under a second, so the 3s
# budget separates them with several-fold margin on either side.
export LC_ALL=C
compile_budget() {
    # $1 source, $2 output, $3 user-CPU budget in seconds.
    local status=0 cpu
    TIMEFORMAT=%U
    { time timeout 30 env -i PATH=/none ./N3 "$1" "$2"; } \
        2>"$tmp/cpu.time" || status=$?
    cpu=$(cat "$tmp/cpu.time")
    if [[ $status != 0 ]]; then
        echo "FAIL native quadratic regression: $1 compile status $status (user CPU ${cpu}s)"
        exit 1
    fi
    if ! awk -v cpu="$cpu" -v budget="$3" \
            'BEGIN { exit !(cpu < budget) }'; then
        echo "FAIL native quadratic regression: $1 took ${cpu}s user CPU, budget $3s"
        exit 1
    fi
    echo "native quadratic regression: $1 compiled in ${cpu}s user CPU (budget $3s)"
}
# Many symbols: 8000 functions and 8000 locals, then 100000 lookups
# of the earliest local and 100000 calls of the last function, the
# worst case for a linear scan of either table (about 1.6 billion
# name comparisons). The product prints v0 + v7999 + f0() + f7999().
awk 'BEGIN {
    fns = 8000; locals = 8000; refs = 100000; calls = 100000
    for (i = 0; i < fns; i++) printf "fn f%d()->int{return %d}\n", i, i
    print "fn main()->int{"
    for (i = 0; i < locals; i++) printf "let v%d=%d\n", i, i
    for (i = 0; i < refs; i++) print "v0"
    for (i = 0; i < calls; i++) printf "f%d()\n", fns - 1
    printf "print(v0+v%d+f0()+f%d())\nreturn 0}\n", locals - 1, fns - 1
}' >manysym.ache
compile_budget manysym.ache manysym.bin 3
timeout 30 env -i PATH=/none ./manysym.bin >"$tmp/actual.out"
printf '15998\n' | cmp - "$tmp/actual.out"
echo "PASS native many-symbols compile is not quadratic"
# One long string literal: 4096 repeats of a 32-byte unit (with
# \n and \t escapes at every unit boundary, so a chunked decode
# cannot drop or mangle them) is a 131072-byte literal. Building
# or emitting it byte by byte with a fresh length scan or copy of
# the prefix per byte is quadratic in its length. The product
# prints the length and the literal itself, compared byte for
# byte against the generated expectation.
awk -v src=longlit.ache -v expected="$tmp/longlit.expected" 'BEGIN {
    unit_src = "abcdefghijklmnopqrstuvwxyz0123\\n\\t"
    unit_out = "abcdefghijklmnopqrstuvwxyz0123\n\t"
    reps = 4096
    printf "fn main() -> int {\n    let s = \"" >src
    for (i = 0; i < reps; i++) printf "%s", unit_src >src
    printf "\"\n    print(len(s))\n    print(s)\n    return 0\n}\n" >src
    printf "%d\n", reps * length(unit_out) >expected
    for (i = 0; i < reps; i++) printf "%s", unit_out >expected
    printf "\n" >expected
}'
compile_budget longlit.ache longlit.bin 3
timeout 30 env -i PATH=/none ./longlit.bin >"$tmp/actual.out"
cmp "$tmp/longlit.expected" "$tmp/actual.out"
echo "PASS native long-literal compile is not quadratic"
echo "ALL NATIVE TESTS PASS"
