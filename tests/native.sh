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
# TMPDIR may be relative; pin $tmp absolute before cd "$w" below,
# or every later "$tmp/..." and the cleanup resolve inside $w.
tmp=$(cd -- "$tmp" && pwd)
trap 'rc=$?; rm -rf -- "$tmp" || true; exit "$rc"' EXIT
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
# The vision fixture is staged under a distinct name for lex/parse
# differential coverage only; it is not runnable and must never
# collide with the real examples/hello.ache staged above.
cp examples/vision/hello.ache "$w/vision-hello.ache"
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
             io.ache maps.ache match.ache strings.ache structs.ache types.ache \
             vision-hello.ache; do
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
timeout 30 env -i PATH=/none ./N3 hello.ache hello.bin
timeout 30 env -i PATH=/none ./hello.bin >"$tmp/actual.out"
cmp "$tmp/actual.out" "$root/tests/hello.expected"
echo "PASS native recursion, arrays and hello"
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
echo "ALL NATIVE TESTS PASS"
