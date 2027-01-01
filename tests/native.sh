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
# for-in walks a snapshot of the elements taken at entry, like
# the C backend: overwriting later elements or pushing inside
# the body cannot change what is visited.
cat >forsnap.ache <<'EOF'
fn main() -> int {
    let mut a = [10, 20, 30, 40, 50]
    let mut i = 0
    for x in a {
        print(x)
        if i < 4 { a[i + 1] = 99 }
        i += 1
    }
    let mut b = ["a", "b", "c"]
    for y in b {
        print(y)
        push(b, "z")
    }
    print(len(b))
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 forsnap.ache forsnap.bin
timeout 30 env -i PATH=/none ./forsnap.bin >"$tmp/actual.out"
"$tmp/seed" check forsnap.ache >/dev/null
"$tmp/seed" emit-c forsnap.ache >"$tmp/forsnap.c"
cc -O1 "$tmp/forsnap.c" -o "$tmp/forsnap.ref"
"$tmp/forsnap.ref" >"$tmp/reference.out"
cmp "$tmp/reference.out" "$tmp/actual.out"
printf '10\n20\n30\n40\n50\na\nb\nc\n6\n' | cmp - "$tmp/actual.out"
echo "PASS native for-in element snapshot differential"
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
# Maps: the example must match its expected output, and each probe
# below must match the seed C backend byte for byte (stdout, stderr
# and exit status). len(map) is not in the language -- the checker
# rejects it -- so map_len is the only length probe and len(map)
# is a rejection case below. Maps have no type annotation either,
# so passing or returning one is likewise a rejection case.
timeout 30 env -i PATH=/none ./N3 maps.ache maps.bin
timeout 30 env -i PATH=/none ./maps.bin >"$tmp/actual.out" 2>"$tmp/actual.err"
cmp "$tmp/actual.out" "$root/tests/maps.expected"
[[ ! -s "$tmp/actual.err" ]]
echo "PASS native maps example"
map_probe() {
    local name=$1
    local want=${2:-0}
    timeout 30 env -i PATH=/none ./N3 "$name.ache" "$name.bin"
    "$tmp/seed" emit-c "$name.ache" >"$name.c"
    cc -O1 "$name.c" -o "$name.ref"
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
# Insert, overwrite, get, has hit/miss, map_len, two independent
# maps, a let mut alias sharing its map, and a global map mutated
# in a function.
cat >mapbasic.ache <<'EOF'
let mut g = map_new()
fn bump(key: string) {
    if map_has(g, key) { map_set(g, key, map_get(g, key) + 1) } else { map_set(g, key, 1) }
}
fn main() {
    let mut m = map_new()
    print(map_len(m))
    print(map_has(m, "a"))
    map_set(m, "a", 1)
    map_set(m, "b", 2)
    map_set(m, "a", 10)
    print(map_get(m, "a"))
    print(map_get(m, "b"))
    print(map_has(m, "a"))
    print(map_has(m, "c"))
    print(map_len(m))
    map_set(m, "b", 2)
    print(map_len(m))
    map_set(m, "c", map_get(m, "a") + map_get(m, "b"))
    map_set(m, "c", map_get(m, "c") + 1)
    print(map_get(m, "c"))
    let mut other = map_new()
    map_set(other, "a", 100)
    print(map_get(m, "a") + map_get(other, "a"))
    let mut alias = m
    map_set(alias, "d", 4)
    print(map_get(m, "d"))
    print(map_len(m))
    map_set(m, "e", 5)
    print(map_get(alias, "e"))
    print(map_len(alias))
    bump("x")
    bump("x")
    bump("y")
    print(map_get(g, "x"))
    print(map_get(g, "y"))
    print(map_len(g))
    m = map_new()
    print(map_len(m))
    print(map_has(m, "a"))
    print(map_get(alias, "d"))
    print(map_len(alias))
}
EOF
map_probe mapbasic
# map_keys is sorted by unsigned byte, so chr(128) and chr(255)
# come after "z"; also covers an empty map and the empty-string key.
cat >mapkeys.ache <<'EOF'
fn main() {
    let mut empty = map_new()
    let none = map_keys(empty)
    print(len(none))
    let mut m = map_new()
    map_set(m, "banana", 3)
    map_set(m, "Apple", 1)
    map_set(m, "apple", 2)
    map_set(m, "10", 10)
    map_set(m, "2", 20)
    map_set(m, "", 0)
    map_set(m, "a", 4)
    map_set(m, "aa", 5)
    map_set(m, "aA", 6)
    map_set(m, "_x", 7)
    map_set(m, "Z", 8)
    map_set(m, "z", 26)
    map_set(m, chr(127), 127)
    map_set(m, chr(128), 128)
    map_set(m, chr(255), 255)
    map_set(m, "banana", 30)
    let ks = map_keys(m)
    print(len(ks))
    print(map_len(m))
    for i in 0..len(ks) {
        print(ks[i])
        print(map_get(m, ks[i]))
    }
    print(byte_at(ks[len(ks) - 4], 0))
    print(byte_at(ks[len(ks) - 3], 0))
    print(byte_at(ks[len(ks) - 2], 0))
    print(byte_at(ks[len(ks) - 1], 0))
}
EOF
map_probe mapkeys
# Hash seeds may differ between runs; sorted output must not.
timeout 30 env -i PATH=/none ./mapkeys.bin \
    >"$tmp/keys-again.out" 2>"$tmp/keys-again.err"
cmp "$tmp/actual.out" "$tmp/keys-again.out"
[[ ! -s "$tmp/keys-again.err" ]]
# Growth thresholds at 12, 23 and 45 distinct keys (checked just
# before, at and just after each, with every key read back), then
# growth and rehashing at 10000 keys, overwrite after growth, and
# collision stress: shared prefixes, shared suffixes, long keys.
cat >mapgrow.ache <<'EOF'
fn main() {
    let mut b = map_new()
    let mut i = 0
    let mut sum = 0
    let mut j = 0
    while i < 46 {
        map_set(b, "b" + str(i), i * 7)
        i += 1
        if i == 11 || i == 12 || i == 13 || i == 22 || i == 23 ||
           i == 24 || i == 44 || i == 45 || i == 46 {
            map_set(b, "b0", 0)
            print(map_len(b))
            sum = 0
            j = 0
            while j < i {
                sum += map_get(b, "b" + str(j))
                j += 1
            }
            print(sum)
            print(map_has(b, "b" + str(i)))
        }
    }
    map_set(b, "b11", -11)
    map_set(b, "b22", -22)
    map_set(b, "b44", -44)
    print(map_len(b))
    print(map_get(b, "b11"))
    print(map_get(b, "b22"))
    print(map_get(b, "b44"))
    print(map_get(b, "b45"))
    let mut m = map_new()
    i = 0
    while i < 10000 {
        map_set(m, "k" + str(i), i)
        i += 1
    }
    print(map_len(m))
    sum = 0
    i = 0
    while i < 10000 {
        sum += map_get(m, "k" + str(i))
        i += 1
    }
    print(sum)
    i = 0
    while i < 10000 {
        map_set(m, "k" + str(i), -i)
        i += 1000
    }
    print(map_len(m))
    print(map_get(m, "k0"))
    print(map_get(m, "k9000"))
    print(map_get(m, "k9999"))
    print(map_has(m, "k10000"))
    let mut c = map_new()
    i = 0
    while i < 2000 {
        map_set(c, "shared-prefix-" + str(i) + "-shared-suffix", i)
        map_set(c, str(i) + "-shared-suffix", 1000000 + i)
        i += 1
    }
    let mut big = ""
    i = 0
    while i < 50 {
        big += "abcdefghij"
        i += 1
    }
    map_set(c, big, 1)
    map_set(c, big + "x", 2)
    map_set(c, "x" + big, 3)
    print(map_len(c))
    sum = 0
    i = 0
    while i < 2000 {
        sum += map_get(c, "shared-prefix-" + str(i) + "-shared-suffix")
        sum += map_get(c, str(i) + "-shared-suffix")
        i += 1
    }
    print(sum)
    print(len(big))
    print(map_get(c, big))
    print(map_get(c, big + "x"))
    print(map_get(c, "x" + big))
    print(map_has(c, big + "y"))
}
EOF
map_probe mapgrow
# Empty-string key and the full int64 value range.
cat >mapvalues.ache <<'EOF'
fn main() {
    let mut m = map_new()
    map_set(m, "", 0)
    map_set(m, "neg", -42)
    map_set(m, "max", 9223372036854775807)
    map_set(m, "min", -9223372036854775807 - 1)
    print(map_get(m, ""))
    print(map_get(m, "neg"))
    print(map_get(m, "max"))
    print(map_get(m, "min"))
    print(map_has(m, ""))
    print(map_len(m))
    map_set(m, "", -1)
    print(map_get(m, ""))
    print(map_len(m))
}
EOF
map_probe mapvalues
echo "PASS native map probes against C reference"
# A map_get miss exits 1 with exactly this stderr, and stdout
# written before the miss is preserved.
cat >mapmiss.ache <<'EOF'
fn main() {
    let mut m = map_new()
    map_set(m, "here", 1)
    print(map_get(m, "here"))
    print("before")
    print(map_get(m, "nope"))
    print("after")
}
EOF
map_probe mapmiss 1
[[ $probe_status == 1 ]]
printf '1\nbefore\n' | cmp - "$tmp/actual.out"
printf 'key not found: nope\n' | cmp - "$tmp/actual.err"
echo "PASS native map_get miss"
# Unsupported map shapes must reject at compile time: rc 1, no
# output file, empty stdout, a native subset diagnostic. The
# native path has no checker, so it must reject these itself.
# That includes len(map) and map_set used as a value: map_set is
# void, statement position only.
map_reject() {
    local name=$1
    local status=0
    timeout 30 env -i PATH=/none ./N3 "$name.ache" "$name.unsupported" \
        >"$tmp/out" 2>"$tmp/err" || status=$?
    [[ $status == 1 && ! -e "$name.unsupported" && ! -s "$tmp/out" ]]
    grep -Eq '^native subset: .+' "$tmp/err"
    [[ $(wc -l <"$tmp/err") == 1 ]]
}
cat >rej-arity.ache <<'EOF'
fn main() {
    let mut m = map_new()
    map_set(m, "a")
}
EOF
cat >rej-get-int.ache <<'EOF'
fn main() {
    print(map_get(3, "a"))
}
EOF
cat >rej-set-string.ache <<'EOF'
fn main() {
    let mut m = map_new()
    map_set(m, "a", "hi")
}
EOF
cat >rej-set-key-int.ache <<'EOF'
fn main() {
    let mut m = map_new()
    map_set(m, 1, 2)
}
EOF
cat >rej-len-map.ache <<'EOF'
fn main() {
    let mut m = map_new()
    map_set(m, "a", 1)
    print(len(m))
}
EOF
cat >rej-set-print.ache <<'EOF'
fn main() {
    let mut m = map_new()
    print(map_set(m, "a", 1))
}
EOF
cat >rej-set-let.ache <<'EOF'
fn main() {
    let mut m = map_new()
    let x = map_set(m, "a", 1)
    print(x)
}
EOF
cat >rej-print.ache <<'EOF'
fn main() {
    let mut m = map_new()
    print(m)
}
EOF
cat >rej-arith.ache <<'EOF'
fn main() {
    let mut m = map_new()
    print(m + 1)
}
EOF
cat >rej-compare.ache <<'EOF'
fn main() {
    let mut m = map_new()
    let mut n = map_new()
    print(m == n)
}
EOF
cat >rej-index.ache <<'EOF'
fn main() {
    let mut m = map_new()
    print(m[0])
}
EOF
cat >rej-for.ache <<'EOF'
fn main() {
    let mut m = map_new()
    for x in m {
        print(x)
    }
}
EOF
cat >rej-array.ache <<'EOF'
fn main() {
    let a = [map_new()]
    print(len(a))
}
EOF
cat >rej-pass.ache <<'EOF'
fn add(m: map) {
    map_set(m, "x", 9)
}
fn main() {
    let mut m = map_new()
    add(m)
    print(map_get(m, "x"))
}
EOF
cat >rej-return.ache <<'EOF'
fn mk() {
    let mut m = map_new()
    map_set(m, "x", 7)
    return m
}
fn main() {
    let m = mk()
    print(map_len(m))
}
EOF
cat >rej-reserved.ache <<'EOF'
fn map_new() -> int {
    return 7
}
fn main() {
    print(map_new())
}
EOF
cat >rej-immutable.ache <<'EOF'
fn main() {
    let m = map_new()
    map_set(m, "a", 1)
    print(map_len(m))
}
EOF
cat >rej-temp.ache <<'EOF'
fn main() {
    map_set(map_new(), "a", 1)
    print(1)
}
EOF
cat >rej-duplicate.ache <<'EOF'
let mut m = map_new()
let mut m = map_new()
fn main() {
    print(map_len(m))
}
EOF
for name in rej-arity rej-get-int rej-set-string rej-set-key-int \
            rej-len-map rej-set-print rej-set-let rej-print \
            rej-arith rej-compare rej-index rej-for rej-array \
            rej-pass rej-return rej-reserved rej-immutable \
            rej-temp rej-duplicate; do
    map_reject "$name"
done
echo "PASS native map rejections"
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
timeout 30 env -i PATH=/none ./N3 boolvoid.ache boolvoid.bin
timeout 30 env -i PATH=/none ./boolvoid.bin >"$tmp/actual.out"
printf '1\n1\n0\n9\n' | cmp - "$tmp/actual.out"
echo "PASS native bool and void shapes"
cat >rej-bool-value.ache <<'EOF'
fn main() {
    let mut m = map_new()
    map_set(m, "a", true)
}
EOF
cat >rej-int-condition.ache <<'EOF'
fn main() {
    let mut m = map_new()
    if map_len(m) {
        print(1)
    }
}
EOF
cat >rej-void-value.ache <<'EOF'
fn g() {
    print(9)
}
fn main() {
    let x = g()
    print(x)
}
EOF
cat >rej-void-return-int.ache <<'EOF'
fn g() {
    return 5
}
fn main() {
    g()
}
EOF
cat >rej-missing-return.ache <<'EOF'
fn f() -> string {
}
fn main() {
    print(f())
}
EOF
cat >rej-main-bool.ache <<'EOF'
fn main() -> bool {
    return true
}
EOF
for name in rej-bool-value rej-int-condition rej-void-value \
            rej-void-return-int rej-missing-return rej-main-bool; do
    map_reject "$name"
done
echo "PASS native bool and void rejections"
# A NUL byte in a file read at runtime traps instead of becoming
# a string that map keys would conflate with its prefix, and a
# NUL in source rejects at compile time like the seed.
cat >nulkey.ache <<'EOF'
fn main() {
    let mut m = map_new()
    let k = read_file("nuldata.bin")
    map_set(m, k, 42)
    print(map_len(m))
}
EOF
printf 'a\0b' >nuldata.bin
timeout 30 env -i PATH=/none ./N3 nulkey.ache nulkey.bin
status=0
timeout 30 env -i PATH=/none ./nulkey.bin >"$tmp/out" 2>"$tmp/err" || status=$?
[[ $status == 1 && ! -s "$tmp/out" ]]
printf 'fn main() { print("a\0b") }\n' >nulsrc.ache
status=0
timeout 30 env -i PATH=/none ./N3 nulsrc.ache nulsrc.unsupported \
    >"$tmp/out" 2>"$tmp/err" || status=$?
[[ $status == 1 && ! -e nulsrc.unsupported ]]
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
# output, instead of reinterpreting bits. There is no float
# array kind, so a float array literal rejects like the checker.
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
operand types for +|fn main() -> int { print(true + 1.5) return 0 }
array element type|fn main() -> int { let a = [1.5, 2.5] print(len(a)) return 0 }
assignment type|fn main() -> int { let mut x = 1.0 x = 2 print(x) return 0 }
assignment type|fn main() -> int { let mut x = 1 x = 2.0 print(x) return 0 }
return type|fn f() -> float { return 1 } fn main() -> int { print(f()) return 0 }
argument type f|fn f(x: float) -> float { return x } fn main() -> int { print(f(1)) return 0 }
str_float type|fn main() -> int { print(str_float(1)) return 0 }
parse_float type|fn main() -> int { print(parse_float(1.5)) return 0 }
abs type|fn main() -> int { print(abs(true)) return 0 }
float literal out of range 1e999|fn main() -> int { print(1e999) return 0 }
float literal out of range 1e-999|fn main() -> int { print(1e-999) return 0 }
if condition type|fn main() -> int { if 1.5 { print(1) } return 0 }
unary operand type|fn main() -> int { print(~1.5) return 0 }
main return type|fn main() -> float { return 1.5 }
EOF
echo "PASS native float rejections"
# The float runtime's own names are reserved here even though
# the seed checker does not reserve them: a user declaration
# with either runtime prefix rejects cleanly instead of
# colliding with the pre-registered runtime.
while IFS='|' read -r name src; do
    printf '%s\n' "$src" >floatbad.ache
    status=0
    timeout 30 env -i PATH=/none ./N3 floatbad.ache floatbad.unsupported \
        </dev/null >"$tmp/out" 2>"$tmp/err" || status=$?
    [[ $status == 1 && ! -e floatbad.unsupported && ! -s "$tmp/out" ]]
    grep -Fxq "native subset: $name" "$tmp/err"
done <<'EOF'
reserved name ache_native_rt_foo|fn ache_native_rt_foo() -> int { return 1 } fn main() -> int { print(ache_native_rt_foo()) return 0 }
reserved name ache_native_rt_x|let ache_native_rt_x = 1 fn main() -> int { print(ache_native_rt_x) return 0 }
reserved name ache_native_cc_*|fn ache_native_cc_big_alloc() -> int { return 1 } fn main() -> int { print(ache_native_cc_big_alloc()) return 0 }
EOF
echo "PASS native float runtime name rejections"
# copy() duplicates arrays (int and string), maps and strings; a
# mutable binding may not alias an immutable array or map, and
# pushing to an immutable array rejects, matching the checker.
# The map copy is mutated and grown past two rehashes while the
# original keeps its length, value and keys, and a global copy
# initializer gets its own array.
cat >copy.ache <<'EOF'
let G = [10];
let mut H = copy(G);
fn main() -> int {
    push(H, 11);
    print(len(G));
    print(len(H));
    print(H[1]);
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
    let mut m = map_new();
    map_set(m, "k", 1);
    let mut n = copy(m);
    map_set(n, "k", 7);
    map_set(n, "j", 8);
    let mut i = 0;
    while i < 40 {
        map_set(n, "k" + str(i), i);
        i += 1;
    }
    map_set(m, "k", 3);
    print(map_len(m));
    print(map_get(m, "k"));
    print(map_len(n));
    print(map_get(n, "k"));
    print(map_get(n, "k39"));
    if map_has(m, "j") { print(1); } else { print(0); }
    if map_has(m, "k39") { print(1); } else { print(0); }
    let mut e = map_new();
    let mut f = copy(e);
    map_set(f, "a", 1);
    print(map_len(e));
    print(map_get(f, "a"));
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
cannot bind a mutable alias of an immutable value to 'b'|fn main() -> int { let a = [1] let mut b = a push(b, 2) return 0 }
cannot assign a mutable alias of an immutable value to 'b'|fn main() -> int { let a = [1] let mut b = [0] b = a push(b, 2) return 0 }
cannot assign a mutable alias of an immutable value to 'b'|fn main() -> int { let a = [1] let mut b = [0] let mut c = (b = a) push(c, 2) return 0 }
cannot bind a mutable alias of an immutable value to 'b'|fn main() -> int { let a = [1] let mut b = match 1 { 1 => a, _ => [9] } push(b, 2) return 0 }
cannot bind a mutable alias of an immutable value to 'n'|fn main() -> int { let m = map_new() let mut n = m map_set(n, "k", 1) return 0 }
cannot bind a mutable alias of an immutable value to 'H'|let G = [1] let mut H = G fn main() -> int { push(H, 2) return 0 }
push on immutable a|fn main() -> int { let a = [1] push(a, 2) return 0 }
assignment to immutable a|fn main() -> int { let a = [1] a = [2] return 0 }
assignment through immutable a|fn main() -> int { let a = [1] a[0] = 2 return 0 }
reserved name copy|fn main() -> int { let copy = [1] print(len(copy)) return 0 }
copy type|fn main() -> int { print(copy(1)) return 0 }
copy type|fn main() -> int { print(copy(1.5)) return 0 }
copy type|fn main() -> int { print(copy(true)) return 0 }
EOF
echo "PASS native copy and immutable alias rejections"
# check/emit used to reject on parse_float, the next
# unsupported builtin in both files. With float support they
# compile whole and agree with the seed: check accepts
# float.ache and emit produces byte-identical C for it.
timeout 30 env -i PATH=/none ./N3 check.ache check.bin
timeout 30 env -i PATH=/none ./check.bin float.ache >"$tmp/actual.out"
printf 'ok\n' | cmp - "$tmp/actual.out"
timeout 30 env -i PATH=/none ./N3 emit.ache emit.bin
timeout 30 env -i PATH=/none ./emit.bin float.ache >"$tmp/actual.out"
cmp "$tmp/float.c" "$tmp/actual.out"
echo "PASS native check/emit compile and match seed"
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
    { time timeout 120 env -i PATH=/none ./N3 "$1" "$2" \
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
# Many symbols: 8000 functions, 32000 globals and 8000 locals, then
# 100000 lookups of the earliest local and 100000 calls of the last
# function, the worst case for a linear scan of either table or of
# the top-level declarations while collecting them. The product
# prints v0 + v7999 + f0() + f7999().
awk 'BEGIN {
    fns = 8000; globals = 32000; locals = 8000; refs = 100000; calls = 100000
    for (i = 0; i < fns; i++) printf "fn f%d()->int{return %d}\n", i, i
    for (i = 0; i < globals; i++) printf "let g%d=%d\n", i, i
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
