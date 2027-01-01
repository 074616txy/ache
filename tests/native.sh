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
    timeout 30 env -i PATH=/none ./N3 "$name.ache" "$name.bin"
    "$tmp/seed" emit-c "$name.ache" >"$name.c"
    cc -O1 "$name.c" -o "$name.ref"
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
map_probe mapmiss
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
# Structs: the example must match its expected output, and each
# probe below must match the seed C backend byte for byte (stdout,
# stderr and exit status).
timeout 30 env -i PATH=/none ./N3 structs.ache structs.bin
timeout 30 env -i PATH=/none ./structs.bin >"$tmp/actual.out" 2>"$tmp/actual.err"
cmp "$tmp/actual.out" "$root/tests/structs.expected"
[[ ! -s "$tmp/actual.err" ]]
echo "PASS native structs example"
struct_probe() {
    local name=$1
    timeout 30 env -i PATH=/none ./N3 "$name.ache" "$name.bin"
    "$tmp/seed" emit-c "$name.ache" >"$name.c"
    cc -O1 "$name.c" -o "$name.ref"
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
# Nested structs three deep, field write chains through
# b.inner.x and w.outer.inner.x (plain and compound), and a
# nested copy that later writes do not reach back into.
cat >structnested.ache <<'EOF'
struct Inner {
    x: int,
    y: int
}
struct Outer {
    inner: Inner,
    tag: int
}
struct Wrap {
    outer: Outer
}
fn main() {
    let mut b = Outer(Inner(1, 2), 7)
    print(b.inner.x)
    print(b.inner.y)
    print(b.tag)
    b.inner.x = 10
    b.inner.y += 20
    print(b.inner.x + b.inner.y)
    let mut w = Wrap(b)
    w.outer.inner.x = 99
    w.outer.tag = 8
    print(b.inner.x)
    print(b.tag)
    print(w.outer.inner.x)
    print(w.outer.tag)
    b = Outer(Inner(3, 4), 9)
    print(b.inner.x * 10 + b.inner.y)
    print(b.tag)
    print(w.outer.inner.y)
}
EOF
struct_probe structnested
# String and bool fields: read, write, compound write,
# concatenation, comparison, len, a bool field as an if
# condition, and same-named fields of different types on
# different structs (field type comes from the owner).
cat >structfields.ache <<'EOF'
struct User {
    name: string,
    age: int,
    active: bool
}
struct Flag {
    on: bool,
    label: string
}
struct ByInt {
    v: int
}
struct ByString {
    v: string
}
fn greet(u: User) -> string {
    return u.name + "!"
}
fn main() {
    let mut u = User("Ada", 36, true)
    print(u.name)
    print(u.age)
    print(u.active)
    u.name = u.name + " Lovelace"
    u.age += 1
    u.active = false
    print(u.name)
    print(u.age)
    print(u.active)
    print(greet(u))
    if u.active { print("on") } else { print("off") }
    print(u.name == "Ada Lovelace")
    print(len(u.name))
    let f = Flag(true, "ready")
    print(f.on)
    print(f.label)
    let a = ByInt(5)
    let b = ByString("five")
    print(a.v + 1)
    print(b.v)
}
EOF
struct_probe structfields
# Copy semantics: let, assignment, parameter and return all
# copy, so writes through the copy never reach the source.
# Includes an immutable global (the globals.ache origin
# shape), a mutable global written in main and in a function,
# and a copy taken from that global.
cat >structcopy.ache <<'EOF'
struct Point {
    x: int,
    y: int
}
let origin = Point(3, 4)
let mut home = Point(1, 1)
fn poke(p: Point) {
    let mut q = p
    q.x = 99
    print(q.x)
}
fn move(p: Point, dx: int) -> Point {
    let mut q = p
    q.x += dx
    return q
}
fn set_home() {
    home.y = 8
}
fn main() {
    print(origin.x + origin.y)
    let a = origin
    let mut b = a
    b.x = 30
    print(a.x)
    print(b.x)
    print(origin.x)
    let mut c = Point(0, 0)
    c = b
    c.y = 44
    print(b.y)
    print(c.y)
    poke(b)
    print(b.x)
    let d = move(b, 5)
    print(b.x)
    print(d.x)
    print(d.y)
    home.x = 9
    set_home()
    print(home.x)
    print(home.y)
    let mut e = home
    e.x = 100
    print(home.x)
    print(e.x)
}
EOF
struct_probe structcopy
# A struct returned from a function and immediately field-read,
# including a nested field, two calls in one expression whose
# results must not clobber each other, and a call nested in
# another call's argument.
cat >structreturn.ache <<'EOF'
struct Inner {
    x: int
}
struct Outer {
    inner: Inner,
    tag: int
}
fn mk(x: int) -> Outer {
    return Outer(Inner(x), x + 1)
}
fn main() {
    print(mk(5).inner.x)
    print(mk(5).tag)
    print(mk(1).inner.x + mk(2).inner.x)
    print(mk(1).tag + mk(2).tag)
    let o = mk(7)
    print(o.inner.x)
    print(o.tag)
    print(mk(mk(3).inner.x).tag)
    if mk(0).inner.x == 0 { print("zero") } else { print("nonzero") }
    let mut p = mk(10)
    p.inner.x += mk(1).inner.x
    print(p.inner.x)
}
EOF
struct_probe structreturn
# Structs created and mutated inside if, while and for bodies
# (range and array iteration), with an outer struct updated
# from each iteration.
cat >structflow.ache <<'EOF'
struct Point {
    x: int,
    y: int
}
fn main() {
    let mut p = Point(0, 0)
    if p.x == 0 {
        p.x = 1
        let q = Point(2, 3)
        print(q.x + q.y)
    } else {
        p.x = 9
        let q = Point(4, 5)
        print(q.x + q.y)
    }
    print(p.x)
    let mut i = 0
    while i < 3 {
        let mut r = Point(i, i * 10)
        r.y += 1
        print(r.x)
        print(r.y)
        p.y += r.y
        i += 1
    }
    print(p.y)
    for j in 0..3 {
        let s = Point(j, j * j)
        print(s.x + s.y)
    }
    for j in [10, 20, 30] {
        let t = Point(j, 1)
        p.x += t.x
    }
    print(p.x)
    if p.y > 30 {
        let mut u = Point(p.x, p.y)
        u.x = 0
        print(u.y)
    }
    print(p.x)
}
EOF
struct_probe structflow
# Shadowing: a parameter and nested lets shadow a global and
# each other, an inner struct shadows an int and a struct of
# another type, and the outer binding is intact afterwards.
cat >structshadow.ache <<'EOF'
struct Point {
    x: int,
    y: int
}
struct Named {
    name: string
}
let p = Point(1, 2)
fn show(p: Point) -> int {
    return p.x
}
fn main() {
    print(p.x)
    let p = Point(3, 4)
    print(p.x)
    if true {
        let p = Point(5, 6)
        print(p.x)
        if true {
            let mut p = Point(7, 8)
            p.x = 70
            print(p.x)
        }
        print(p.x)
        let p2 = Named("inner")
        print(p2.name)
    }
    print(p.x)
    print(p.y)
    print(show(Point(9, 10)))
    print(p.x)
    let n = 1
    if true {
        let n = Point(11, 12)
        print(n.x + n.y)
    }
    print(n)
    if true {
        let p = Named("shadowed")
        print(p.name)
    }
    print(p.x)
}
EOF
struct_probe structshadow
echo "PASS native struct probes against C reference"
# Unsupported struct shapes must reject at compile time: rc 1, no
# output file, empty stdout, a native subset diagnostic. The
# native path has no checker, so it must reject these itself.
# Only the float field is checker-valid (the C backend runs it);
# it is a native subset rejection. Every other case here is
# already rejected by the checker -- unknown field, wrong
# construction arity or field kind, print(struct), struct ==
# struct, writing through an immutable binding, and an array of
# structs (array elements are int or string only).
struct_reject() {
    local name=$1
    local status=0
    timeout 30 env -i PATH=/none ./N3 "$name.ache" "$name.unsupported" \
        >"$tmp/out" 2>"$tmp/err" || status=$?
    [[ $status == 1 && ! -e "$name.unsupported" && ! -s "$tmp/out" ]]
    grep -Eq '^native subset: .+' "$tmp/err"
}
cat >srej-float.ache <<'EOF'
struct G {
    f: float
}
fn main() {
    let g = G(1.5)
    print(g.f)
}
EOF
cat >srej-unknown-field.ache <<'EOF'
struct Point {
    x: int,
    y: int
}
fn main() {
    let p = Point(1, 2)
    print(p.zzz)
}
EOF
cat >srej-arity-few.ache <<'EOF'
struct Point {
    x: int,
    y: int
}
fn main() {
    let p = Point(1)
    print(p.x)
}
EOF
cat >srej-arity-many.ache <<'EOF'
struct Point {
    x: int,
    y: int
}
fn main() {
    let p = Point(1, 2, 3)
    print(p.x)
}
EOF
cat >srej-kind.ache <<'EOF'
struct Point {
    x: int,
    y: int
}
fn main() {
    let p = Point("s", 2)
    print(p.x)
}
EOF
cat >srej-kind-nested.ache <<'EOF'
struct Inner {
    x: int
}
struct Outer {
    inner: Inner
}
fn main() {
    let o = Outer(1)
    print(o.inner.x)
}
EOF
cat >srej-print.ache <<'EOF'
struct Point {
    x: int,
    y: int
}
fn main() {
    let p = Point(1, 2)
    print(p)
}
EOF
cat >srej-compare.ache <<'EOF'
struct Point {
    x: int,
    y: int
}
fn main() {
    let p = Point(1, 2)
    let q = Point(1, 2)
    print(p == q)
}
EOF
cat >srej-immutable.ache <<'EOF'
struct Point {
    x: int,
    y: int
}
fn main() {
    let p = Point(1, 2)
    p.x = 3
    print(p.x)
}
EOF
cat >srej-immutable-nested.ache <<'EOF'
struct Inner {
    x: int
}
struct Outer {
    inner: Inner
}
fn main() {
    let o = Outer(Inner(1))
    o.inner.x = 2
    print(o.inner.x)
}
EOF
cat >srej-array.ache <<'EOF'
struct Point {
    x: int,
    y: int
}
fn main() {
    let a = [Point(1, 2), Point(3, 4)]
    print(a[0].x)
    print(a[1].y)
}
EOF
for name in srej-float srej-unknown-field srej-arity-few \
            srej-arity-many srej-kind srej-kind-nested \
            srej-print srej-compare srej-immutable \
            srej-immutable-nested srej-array; do
    struct_reject "$name"
done
echo "PASS native struct rejections"
# Known subset limits must reject cleanly: rc 1, no output file.
# check/emit now get past map_new and reject on index_of, the next
# unsupported builtin in both files.
for f in check emit fib; do
    status=0
    timeout 30 env -i PATH=/none ./N3 "$f.ache" "$f.unsupported" \
        >"$tmp/out" 2>"$tmp/err" || status=$?
    [[ $status == 1 && ! -e "$f.unsupported" && ! -s "$tmp/out" ]]
    if [[ $f == fib ]]; then
        grep -Fxq 'native subset: expression float at line 21' "$tmp/err"
    else
        grep -Fxq 'native subset: unsupported function index_of' "$tmp/err"
    fi
done
echo "PASS native subset rejections"
echo "ALL NATIVE TESTS PASS"
