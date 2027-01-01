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
parse_float|fn main() -> int { print(parse_float()) return 0 }
str_float|fn main() -> int { print(str_float(1.0, 2.0)) return 0 }
eprint|fn main() -> int { eprint() return 0 }
f|fn f(x: int) -> int { return x } fn main() -> int { print(f()) return 0 }
EOF
echo "PASS native arity rejections"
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
timeout 30 env -i PATH=/none ./N3 float.ache float.bin
timeout 30 env -i PATH=/none ./float.bin >"$tmp/actual.out"
"$tmp/seed" check float.ache >/dev/null
"$tmp/seed" emit-c float.ache >"$tmp/float.c"
cc -O1 "$tmp/float.c" -o "$tmp/float.ref"
"$tmp/float.ref" >"$tmp/reference.out"
cmp "$tmp/reference.out" "$tmp/actual.out"
echo "PASS native float differential"
# fib.ache prints a float product; it compiles and runs now.
timeout 30 env -i PATH=/none ./N3 fib.ache fib.bin
timeout 30 env -i PATH=/none ./fib.bin >"$tmp/actual.out"
"$tmp/seed" emit-c fib.ache >"$tmp/fib.c"
cc -O1 "$tmp/fib.c" -o "$tmp/fib.ref"
"$tmp/fib.ref" >"$tmp/reference.out"
cmp "$tmp/reference.out" "$tmp/actual.out"
printf 'hello ache\n0\n1\n1\n2\n3\n5\n8\n13\n21\n34\n5050\n6\n1\n' \
    | cmp - "$tmp/actual.out"
echo "PASS native fib example"
# Float shapes the checker rejects reject here too: rc 1, no
# output, instead of reinterpreting bits.
while IFS='|' read -r name src; do
    printf '%s\n' "$src" >floatbad.ache
    status=0
    timeout 30 env -i PATH=/none ./N3 floatbad.ache floatbad.unsupported \
        </dev/null >"$tmp/out" 2>"$tmp/err" || status=$?
    [[ $status == 1 && ! -e floatbad.unsupported && ! -s "$tmp/out" ]]
    grep -Fxq "native subset: $name" "$tmp/err"
    if "$tmp/seed" check floatbad.ache </dev/null >/dev/null 2>&1; then
        echo "seed checker accepted float shape: $src"
        exit 1
    fi
done <<'EOF'
operator % on float|fn main() -> int { print(1.5 % 1.0) return 0 }
operand types for ==|fn main() -> int { print(1.0 == 1) return 0 }
assignment type|fn main() -> int { let mut x = 1.0 x = 2 print(x) return 0 }
assignment type|fn main() -> int { let mut x = 1 x = 2.0 print(x) return 0 }
return type|fn f() -> float { return 1 } fn main() -> int { print(f()) return 0 }
argument type f|fn f(x: float) -> float { return x } fn main() -> int { print(f(1)) return 0 }
str_float type|fn main() -> int { print(str_float(1)) return 0 }
parse_float type|fn main() -> int { print(parse_float(1.5)) return 0 }
float literal out of range 1e999|fn main() -> int { print(1e999) return 0 }
float literal out of range 1e-999|fn main() -> int { print(1e-999) return 0 }
condition type|fn main() -> int { if 1.5 { print(1) } return 0 }
unary type|fn main() -> int { print(~1.5) return 0 }
main return type|fn main() -> float { return 1.5 }
EOF
echo "PASS native float rejections"
# copy() duplicates arrays (int and string) and strings; a mutable
# binding may not alias an immutable array, and pushing to an
# immutable array rejects, matching the checker.
cat >copy.ache <<'EOF'
fn main() -> int {
    let a = [1, 2];
    let mut b = copy(a);
    push(b, 3);
    b[0] = 9;
    print(len(a));
    print(a[0]);
    print(len(b));
    print(b[0]);
    let s = "hi";
    let mut t = copy(s);
    t += "!";
    print(s);
    print(t);
    let mut xs = ["x", "y"];
    let mut ys = copy(xs);
    push(ys, "z");
    print(len(xs));
    print(ys[2]);
    return 0;
}
EOF
timeout 30 env -i PATH=/none ./N3 copy.ache copy.bin
timeout 30 env -i PATH=/none ./copy.bin >"$tmp/actual.out"
"$tmp/seed" emit-c copy.ache >"$tmp/copy.c"
cc -O1 "$tmp/copy.c" -o "$tmp/copy.ref"
"$tmp/copy.ref" >"$tmp/reference.out"
cmp "$tmp/reference.out" "$tmp/actual.out"
while IFS='|' read -r name src; do
    printf '%s\n' "$src" >aliasbad.ache
    status=0
    timeout 30 env -i PATH=/none ./N3 aliasbad.ache aliasbad.unsupported \
        </dev/null >"$tmp/out" 2>"$tmp/err" || status=$?
    [[ $status == 1 && ! -e aliasbad.unsupported && ! -s "$tmp/out" ]]
    grep -Fxq "native subset: $name" "$tmp/err"
    if "$tmp/seed" check aliasbad.ache </dev/null >/dev/null 2>&1; then
        echo "seed checker accepted alias shape: $src"
        exit 1
    fi
done <<'EOF'
mutable alias of immutable b|fn main() -> int { let a = [1] let mut b = a push(b, 2) return 0 }
mutable alias of immutable b|fn main() -> int { let a = [1] let mut b = [0] b = a push(b, 2) return 0 }
push to immutable a|fn main() -> int { let a = [1] push(a, 2) return 0 }
assign to immutable a|fn main() -> int { let a = [1] a = [2] return 0 }
assign through immutable a|fn main() -> int { let a = [1] a[0] = 2 return 0 }
copy type|fn main() -> int { print(copy(1)) return 0 }
EOF
echo "PASS native copy and immutable alias rejections"
# Known subset limits must reject cleanly: rc 1, no output file.
for f in check emit; do
    status=0
    timeout 30 env -i PATH=/none ./N3 "$f.ache" "$f.unsupported" \
        >"$tmp/out" 2>"$tmp/err" || status=$?
    [[ $status == 1 && ! -e "$f.unsupported" && ! -s "$tmp/out" ]]
    grep -Fxq 'native subset: unsupported function map_new' "$tmp/err"
done
echo "PASS native subset rejections"
echo "ALL NATIVE TESTS PASS"
