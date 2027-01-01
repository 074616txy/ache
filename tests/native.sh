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
# split("", ",") is the empty array, matching the C backend.
cat >split.ache <<'EOF'
fn main() -> int {
    let mut parts = split("", ",")
    print(len(parts))
    push(parts, "x")
    print(len(parts))
    print(join(parts, ""))
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 split.ache split.bin
timeout 30 env -i PATH=/none ./split.bin >"$tmp/actual.out"
"$tmp/seed" check split.ache >/dev/null
"$tmp/seed" emit-c split.ache >"$tmp/split.c"
cc -O1 "$tmp/split.c" -o "$tmp/split.ref"
"$tmp/split.ref" >"$tmp/reference.out"
cmp "$tmp/reference.out" "$tmp/actual.out"
printf '0\n1\nx\n' | cmp - "$tmp/actual.out"
echo "PASS native split empty string differential"
# index_of, lower and replace match the C backend, including
# empty-needle and overlap cases the checker relies on.
cat >strbuiltins.ache <<'EOF'
fn main() -> int {
    print(index_of("hello", "ll"))
    print(index_of("hello", "z"))
    print(index_of("hello", ""))
    print(index_of("", ""))
    print(index_of("", "a"))
    print(index_of("ab", "abc"))
    print(index_of("aaaa", "aa"))
    let s = "AbC xYz"
    print(lower(s))
    print(s)
    print(lower("@AZ[\\]^_`az"))
    print(len(lower("HELLO")))
    print(replace("aaa", "aa", "b"))
    print(replace("hello world", "o", "0"))
    print(replace("abc", "", "x"))
    print(replace("abc", "z", "x"))
    print(replace("a-b-c", "-", ""))
    print(replace("mississippi", "ss", "SS"))
    print(replace("hello", "l", "L") + "!")
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 strbuiltins.ache strbuiltins.bin
timeout 30 env -i PATH=/none ./strbuiltins.bin >"$tmp/actual.out"
"$tmp/seed" check strbuiltins.ache >/dev/null
"$tmp/seed" emit-c strbuiltins.ache >"$tmp/strbuiltins.c"
cc -O1 "$tmp/strbuiltins.c" -o "$tmp/strbuiltins.ref"
"$tmp/strbuiltins.ref" >"$tmp/reference.out"
cmp "$tmp/reference.out" "$tmp/actual.out"
printf '2\n-1\n0\n0\n-1\n-1\n0\nabc xyz\nAbC xYz\n@az[\\]^_`az\n5\nba\nhell0 w0rld\nabc\nabc\nabc\nmiSSiSSippi\nheLLo!\n' \
    | cmp - "$tmp/actual.out"
echo "PASS native index_of lower replace differential"
# Wrong-arity calls reject cleanly (rc 1, no output), as the
# checker rejects them, instead of reading unset registers.
while IFS='|' read -r name src; do
    printf '%s\n' "$src" >arity.ache
    status=0
    timeout 30 env -i PATH=/none ./N3 arity.ache arity.unsupported \
        </dev/null >"$tmp/out" 2>"$tmp/err" || status=$?
    [[ $status == 1 && ! -e arity.unsupported && ! -s "$tmp/out" ]]
    grep -Fxq "native subset: arity $name" "$tmp/err"
    if "$tmp/seed" check arity.ache </dev/null >/dev/null 2>&1; then
        echo "seed checker accepted wrong-arity $name"
        exit 1
    fi
done <<'EOF'
len|fn main() -> int { print(len()) return 0 }
len|fn main() -> int { print(len("a", "b")) return 0 }
push|fn main() -> int { let mut a = [1] push(a) return 0 }
index_of|fn main() -> int { print(index_of("a")) return 0 }
replace|fn main() -> int { print(replace("a", "b")) return 0 }
lower|fn main() -> int { print(lower("a", "b")) return 0 }
split|fn main() -> int { print(len(split(""))) return 0 }
arg_count|fn main() -> int { print(arg_count(1)) return 0 }
print|fn main() -> int { print() return 0 }
exit|fn main() -> int { exit() return 0 }
slice|fn main() -> int { print(slice("abc", 1)) return 0 }
byte_at|fn main() -> int { print(byte_at("a")) return 0 }
contains|fn main() -> int { print(contains("a")) return 0 }
str|fn main() -> int { print(str()) return 0 }
chr|fn main() -> int { print(chr(65, 66)) return 0 }
is_digit|fn main() -> int { print(is_digit()) return 0 }
arg|fn main() -> int { print(arg()) return 0 }
read_file|fn main() -> int { print(read_file()) return 0 }
write_bytes|fn main() -> int { print(write_bytes("x")) return 0 }
make_executable|fn main() -> int { print(make_executable()) return 0 }
join|fn main() -> int { print(join(split("", ","))) return 0 }
eprint|fn main() -> int { eprint() return 0 }
f|fn f(x: int) -> int { return x } fn main() -> int { print(f()) return 0 }
EOF
echo "PASS native arity rejections"
# Wrong-kind string arguments reject cleanly too, in every
# position, instead of reaching the runtime as raw pointers.
while IFS='|' read -r name src; do
    printf '%s\n' "$src" >kind.ache
    status=0
    timeout 30 env -i PATH=/none ./N3 kind.ache kind.unsupported \
        </dev/null >"$tmp/out" 2>"$tmp/err" || status=$?
    [[ $status == 1 && ! -e kind.unsupported && ! -s "$tmp/out" ]]
    grep -Fxq "native subset: $name type" "$tmp/err"
    if "$tmp/seed" check kind.ache </dev/null >/dev/null 2>&1; then
        echo "seed checker accepted wrong-kind $name"
        exit 1
    fi
done <<'KIND_EOF'
index_of|fn main() -> int { print(index_of("hello", 65)) return 0 }
index_of|fn main() -> int { print(index_of("hello", true)) return 0 }
contains|fn main() -> int { print(contains("hello", 65)) return 0 }
replace|fn main() -> int { print(replace("aaa", 65, "b")) return 0 }
replace|fn main() -> int { print(replace("aaa", "a", 66)) return 0 }
KIND_EOF
echo "PASS native string kind rejections"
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
