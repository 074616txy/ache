#!/usr/bin/env bash
# Native subset bootstrap: checker + encoder + lower, assembled by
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
    awk '/^fn main\(\)/{exit} {print}' compiler/check.ache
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
# The checker decides what is legal: a program the seed rejects must
# come back from the native compiler with the same stdout, stderr
# and exit status, and leave no output file.
seed_reject() {
    local want=0 got=0
    "$tmp/seed" check "$1" </dev/null \
        >"$tmp/reference.out" 2>"$tmp/reference.err" || want=$?
    rm -f rejected.bin
    timeout 30 env -i PATH=/none ./N3 "$1" rejected.bin </dev/null \
        >"$tmp/actual.out" 2>"$tmp/actual.err" || got=$?
    if [[ $want != 1 || $got != 1 || -e rejected.bin ]] ||
       ! cmp "$tmp/reference.out" "$tmp/actual.out" ||
       ! cmp "$tmp/reference.err" "$tmp/actual.err"; then
        echo "FAIL native rejection of $1: status $got, seed $want"
        cat "$tmp/reference.err" "$tmp/actual.err"
        exit 1
    fi
}
# The output must be new, as the usage says: an existing output
# (regular file, fifo, device, directory), a standard-stream
# name, or the input itself is refused before anything is read
# or written. write_bytes itself truncates in every generation
# now, so without the guard a fifo output would hang, /dev/null
# would report success, the ELF image would dump to /dev/stdout,
# and input == output would replace the source. All are IO
# errors (exit 2) with no binary on stdout, and the source
# survives. A new output still compiles and runs.
cat >outguard.ache <<'EOF'
fn main() -> int {
    print("guard")
    return 0
}
EOF
mkfifo outguard.fifo
mkdir outguard.dir
printf 'old\n' >outguard.old
for out in outguard.fifo /dev/null /dev/stdout /dev/stderr \
           outguard.dir outguard.old; do
    status=0
    timeout 30 env -i PATH=/none ./N3 outguard.ache "$out" \
        </dev/null >"$tmp/out" 2>"$tmp/err" || status=$?
    [[ $status == 2 && ! -s "$tmp/out" ]]
    grep -Fxq "error: output already exists: $out" "$tmp/err"
done
printf 'old\n' | cmp - outguard.old
status=0
timeout 30 env -i PATH=/none ./N3 outguard.ache outguard.ache \
    </dev/null >"$tmp/out" 2>"$tmp/err" || status=$?
[[ $status == 2 && ! -s "$tmp/out" ]]
grep -Fxq "error: output is the input file: outguard.ache" "$tmp/err"
grep -Fq 'print("guard")' outguard.ache
printf 'old\n' >"outguard$(printf '\033')[31m.old"
status=0
timeout 30 env -i PATH=/none ./N3 outguard.ache \
    "outguard$(printf '\033')[31m.old" \
    </dev/null >"$tmp/out" 2>"$tmp/err" || status=$?
[[ $status == 2 && ! -s "$tmp/out" ]]
printf 'error: output already exists: outguard\\x1b[31m.old\n' \
    | cmp - "$tmp/err"
timeout 30 env -i PATH=/none ./N3 outguard.ache outguard.bin
timeout 30 env -i PATH=/none ./outguard.bin >"$tmp/actual.out"
printf 'guard\n' | cmp - "$tmp/actual.out"
echo "PASS native output path guard"
# The stat probes the guard uses are native builtins now, with
# the C backend's contract: follow symlinks, a missing path or
# broken symlink is false (or -1 for size), never a trap.
printf 'abcde' >statprobe.txt
mkdir statprobe.dir
mkfifo statprobe.fifo
ln -s statprobe.txt statprobe.link
ln -s no-such-target statprobe.broken
cat >statprobe.ache <<'EOF'
fn main() -> int {
    print(file_exists("statprobe.txt"))
    print(is_file("statprobe.txt"))
    print(is_dir("statprobe.txt"))
    print(file_size("statprobe.txt"))
    print(file_exists("statprobe.dir"))
    print(is_dir("statprobe.dir"))
    print(is_file("statprobe.dir"))
    print(file_size("statprobe.dir"))
    print(file_exists("statprobe.fifo"))
    print(is_file("statprobe.fifo"))
    print(is_dir("statprobe.fifo"))
    print(file_size("statprobe.fifo"))
    print(file_exists("statprobe.link"))
    print(is_file("statprobe.link"))
    print(file_size("statprobe.link"))
    print(file_exists("statprobe.broken"))
    print(is_file("statprobe.broken"))
    print(file_size("statprobe.broken"))
    print(file_exists("statprobe.missing"))
    print(file_size("statprobe.missing"))
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 statprobe.ache statprobe.bin
"$tmp/seed" emit-c statprobe.ache >statprobe.c
cc -O1 statprobe.c -o statprobe.ref
timeout 30 env -i PATH=/none ./statprobe.bin >"$tmp/actual.out"
timeout 30 env -i PATH=/none ./statprobe.ref >"$tmp/reference.out"
cmp "$tmp/reference.out" "$tmp/actual.out"
printf '1\n1\n0\n5\n1\n1\n0\n-1\n1\n0\n0\n-1\n1\n1\n5\n0\n0\n-1\n0\n-1\n' \
    | cmp - "$tmp/actual.out"
for src in 'fn main() -> int { print(file_exists()) return 0 }' \
           'fn main() -> int { print(is_file("a", "b")) return 0 }' \
           'fn main() -> int { print(file_size(3)) return 0 }'; do
    printf '%s\n' "$src" >statbad.ache
    seed_reject statbad.ache
done
echo "PASS native stat probes against C reference"
# write_bytes and make_executable match the C backend: an
# existing file is truncated and rewritten, an IO failure is
# false (never a trap), a byte outside 0..255 traps before the
# file is touched, and make_executable adds the execute bits
# to the current mode instead of forcing 0700.
cat >writebytes.ache <<'EOF'
fn main() -> int {
    print(write_bytes("wb.bin", [65, 66]))
    print(write_bytes("wb.bin", [67]))
    print(write_bytes("no-dir/x.bin", [65]))
    print(write_bytes("empty.bin", []))
    print(make_executable("wb.bin"))
    print(make_executable("missing"))
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 writebytes.ache writebytes.bin
"$tmp/seed" emit-c writebytes.ache >writebytes.c
cc -O1 writebytes.c -o writebytes.ref
mkdir wb-native wb-cref
(cd wb-native && timeout 30 env -i PATH=/none ../writebytes.bin \
    >"$tmp/actual.out" 2>"$tmp/actual.err")
(cd wb-cref && timeout 30 env -i PATH=/none ../writebytes.ref \
    >"$tmp/reference.out" 2>"$tmp/reference.err")
cmp "$tmp/reference.out" "$tmp/actual.out"
cmp "$tmp/reference.err" "$tmp/actual.err"
printf '1\n1\n0\n1\n1\n0\n' | cmp - "$tmp/actual.out"
cmp wb-cref/wb.bin wb-native/wb.bin
printf 'C' | cmp - wb-native/wb.bin
[[ ! -s wb-native/empty.bin ]]
[[ $(stat -c %a wb-native/wb.bin) == $(stat -c %a wb-cref/wb.bin) ]]
cat >writebad.ache <<'EOF'
fn main() -> int {
    print(write_bytes("bad.bin", [65, 256]))
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 writebad.ache writebad.bin
"$tmp/seed" emit-c writebad.ache >writebad.c
cc -O1 writebad.c -o writebad.ref
for d in wb-native wb-cref; do
    printf 'keep' >"$d/bad.bin"
done
status=0
(cd wb-native && timeout 30 env -i PATH=/none ../writebad.bin \
    >"$tmp/actual.out" 2>"$tmp/actual.err") || status=$?
[[ $status == 1 && ! -s "$tmp/actual.out" ]]
printf 'write_bytes: byte out of range\n' | cmp - "$tmp/actual.err"
printf 'keep' | cmp - wb-native/bad.bin
status=0
(cd wb-cref && timeout 30 env -i PATH=/none ../writebad.ref \
    >"$tmp/reference.out" 2>"$tmp/reference.err") || status=$?
[[ $status == 1 ]]
cmp "$tmp/reference.err" "$tmp/actual.err"
printf 'keep' | cmp - wb-cref/bad.bin
cat >makeexec.ache <<'EOF'
fn main() -> int {
    print(make_executable("f600"))
    print(make_executable("f644"))
    print(make_executable("f777"))
    print(make_executable("f444"))
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 makeexec.ache makeexec.bin
"$tmp/seed" emit-c makeexec.ache >makeexec.c
cc -O1 makeexec.c -o makeexec.ref
for d in wb-native wb-cref; do
    for m in 600 644 777 444; do
        printf 'x' >"$d/f$m"
        chmod "$m" "$d/f$m"
    done
done
(cd wb-native && timeout 30 env -i PATH=/none ../makeexec.bin \
    >"$tmp/actual.out" 2>"$tmp/actual.err")
(cd wb-cref && timeout 30 env -i PATH=/none ../makeexec.ref \
    >"$tmp/reference.out" 2>"$tmp/reference.err")
cmp "$tmp/reference.out" "$tmp/actual.out"
for m in 600 644 777 444; do
    [[ $(stat -c %a "wb-native/f$m") == $(stat -c %a "wb-cref/f$m") ]]
done
[[ $(stat -c %a wb-native/f600) == 711 ]]
[[ $(stat -c %a wb-native/f644) == 755 ]]
[[ $(stat -c %a wb-native/f777) == 777 ]]
[[ $(stat -c %a wb-native/f444) == 555 ]]
# The standard-stream names are the streams themselves, as in
# the C backend: /dev/stdout and /dev/stderr write to fd 1 and
# 2 without reopening (a redirected file must not be truncated),
# and /dev/stdin is false with the input file untouched.
cat >writestd.ache <<'EOF'
fn main() -> int {
    print("before")
    print(write_bytes("/dev/stdout", [88, 10]))
    print(write_bytes("/dev/stderr", [89, 10]))
    print(write_bytes("/dev/stdin", [90, 10]))
    print("after")
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 writestd.ache writestd.bin
"$tmp/seed" emit-c writestd.ache >writestd.c
cc -O1 writestd.c -o writestd.ref
printf 'stdin-data\n' >wb-native/stdin.txt
printf 'stdin-data\n' >wb-cref/stdin.txt
(cd wb-native && timeout 30 env -i PATH=/none ../writestd.bin \
    <stdin.txt >"$tmp/actual.out" 2>"$tmp/actual.err")
(cd wb-cref && timeout 30 env -i PATH=/none ../writestd.ref \
    <stdin.txt >"$tmp/reference.out" 2>"$tmp/reference.err")
cmp "$tmp/reference.out" "$tmp/actual.out"
cmp "$tmp/reference.err" "$tmp/actual.err"
printf 'before\nX\n1\n1\n0\nafter\n' | cmp - "$tmp/actual.out"
printf 'Y\n' | cmp - "$tmp/actual.err"
printf 'stdin-data\n' | cmp - wb-native/stdin.txt
echo "PASS native write_bytes and make_executable against C reference"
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
# The search family is polymorphic like the C backend: strings
# search for a substring (last_index_of and count included,
# empty-needle and non-overlapping-count cases), arrays for an
# element of their own kind, empty arrays included.
cat >search.ache <<'EOF'
fn main() -> int {
    print(last_index_of("abca", "a"))
    print(last_index_of("abca", "z"))
    print(last_index_of("abc", ""))
    print(last_index_of("", ""))
    print(last_index_of("", "a"))
    print(last_index_of("aaaa", "aa"))
    print(count("aaa", "aa"))
    print(count("aaaa", "aa"))
    print(count("abc", ""))
    print(count("", ""))
    print(count("", "a"))
    print(count("mississippi", "ss"))
    let a = [5, 6, 5, 6, 5]
    print(contains(a, 6))
    print(contains(a, 9))
    print(index_of(a, 5))
    print(index_of(a, 9))
    print(last_index_of(a, 5))
    print(last_index_of(a, 9))
    print(count(a, 5))
    print(count(a, 9))
    let s = ["x", "y", "x"]
    print(contains(s, "y"))
    print(contains(s, "z"))
    print(index_of(s, "x"))
    print(last_index_of(s, "x"))
    print(count(s, "x"))
    print(contains([], 1))
    print(index_of([], 1))
    print(last_index_of([], 1))
    print(count([], 1))
    print(contains(split("", ","), "x"))
    print(count(split("", ","), "x"))
    let mut big = [0]
    let mut i = 0
    while i < 10000 { push(big, i % 7) i += 1 }
    print(count(big, 3))
    print(last_index_of(big, 6))
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 search.ache search.bin
timeout 30 env -i PATH=/none ./search.bin >"$tmp/actual.out"
"$tmp/seed" check search.ache >/dev/null
"$tmp/seed" emit-c search.ache >"$tmp/search.c"
cc -O1 "$tmp/search.c" -o "$tmp/search.ref"
"$tmp/search.ref" >"$tmp/reference.out"
cmp "$tmp/reference.out" "$tmp/actual.out"
echo "PASS native search family differential"
# upper, trim, trim_chars, is_alpha and is_space match the C
# backend: ASCII-only case folding (high bytes pass through),
# the trim/is_space set is exactly {space, tab, LF, CR} --
# vertical tab and form feed are not space -- an empty cutset
# is the identity, and the predicates answer false outside
# their byte ranges, negative and oversized inputs included.
cat >trimcase.ache <<'EOF'
fn bit(b: bool) -> int {
    if b { return 1 }
    return 0
}
fn main() -> int {
    print("[" + upper("") + "]")
    let s = "AbC xYz09!@"
    print(upper(s))
    print(s)
    print(upper("@az[\\]^_`az{"))
    let hi = upper(chr(200) + "a" + chr(255) + "z")
    print(len(hi))
    print(byte_at(hi, 0))
    print(byte_at(hi, 1))
    print(byte_at(hi, 2))
    print(byte_at(hi, 3))
    print("[" + trim("") + "]")
    print(len(trim(" \t\n\r ")))
    print("[" + trim(" \t hello world \r\n") + "]")
    print("[" + trim("  a b  ") + "]")
    let vt = trim(chr(11) + "x" + chr(12))
    print(len(vt))
    print(byte_at(vt, 0))
    print(byte_at(vt, 2))
    print("[" + trim_chars("", "xy") + "]")
    print("[" + trim_chars(" hello ", "") + "]")
    print("[" + trim_chars("xyxhelloxy", "xy") + "]")
    print(len(trim_chars("aaa", "a")))
    print("[" + trim_chars("aabbaa", "ab") + "]")
    print("[" + trim_chars("abca", "ac") + "]")
    print("[" + trim_chars(" \t a \t", " \t") + "]")
    print(bit(is_alpha(64)))
    print(bit(is_alpha(65)))
    print(bit(is_alpha(90)))
    print(bit(is_alpha(91)))
    print(bit(is_alpha(96)))
    print(bit(is_alpha(97)))
    print(bit(is_alpha(122)))
    print(bit(is_alpha(123)))
    print(bit(is_alpha(48)))
    print(bit(is_alpha(0)))
    print(bit(is_alpha(0 - 1)))
    print(bit(is_alpha(256)))
    print(bit(is_space(8)))
    print(bit(is_space(9)))
    print(bit(is_space(10)))
    print(bit(is_space(11)))
    print(bit(is_space(12)))
    print(bit(is_space(13)))
    print(bit(is_space(31)))
    print(bit(is_space(32)))
    print(bit(is_space(33)))
    print(bit(is_space(0)))
    print(bit(is_space(0 - 32)))
    print(bit(is_space(288)))
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 trimcase.ache trimcase.bin
timeout 30 env -i PATH=/none ./trimcase.bin >"$tmp/actual.out"
"$tmp/seed" check trimcase.ache >/dev/null
"$tmp/seed" emit-c trimcase.ache >"$tmp/trimcase.c"
cc -O1 "$tmp/trimcase.c" -o "$tmp/trimcase.ref"
"$tmp/trimcase.ref" >"$tmp/reference.out"
cmp "$tmp/reference.out" "$tmp/actual.out"
printf '[]\nABC XYZ09!@\nAbC xYz09!@\n@AZ[\\]^_`AZ{\n4\n200\n65\n255\n90\n[]\n0\n[hello world]\n[a b]\n3\n11\n12\n[]\n[ hello ]\n[hello]\n0\n[]\n[b]\n[a]\n0\n1\n1\n0\n0\n1\n1\n0\n0\n0\n0\n0\n0\n1\n1\n0\n0\n1\n0\n1\n0\n0\n0\n0\n' \
    | cmp - "$tmp/actual.out"
echo "PASS native upper trim trim_chars is_alpha is_space differential"
# starts_with, ends_with, index_of_from, repeat, pad_left,
# pad_right and parse_int match the C backend, including the
# empty-string, empty-needle/pad, already-wide, negative
# count/width and INT64_MIN/MAX edges. The probe helper
# compares stdout, stderr and exit status against the C
# reference, so the trap cases below pin all three.
strsearch_probe() {
    local name=$1
    local want=${2:-0}
    timeout 30 env -i PATH=/none ./N3 "$name.ache" "$name.bin"
    "$tmp/seed" check "$name.ache" >/dev/null
    "$tmp/seed" emit-c "$name.ache" >"$name.c"
    cc -O1 "$name.c" -o "$name.ref"
    probe_status=0
    timeout 30 env -i PATH=/none "./$name.bin" \
        >"$tmp/actual.out" 2>"$tmp/actual.err" || probe_status=$?
    probe_ref_status=0
    timeout 30 env -i PATH=/none "./$name.ref" \
        >"$tmp/reference.out" 2>"$tmp/reference.err" \
        || probe_ref_status=$?
    [[ $probe_status == "$want" && $probe_ref_status == "$want" ]]
    cmp "$tmp/reference.out" "$tmp/actual.out"
    cmp "$tmp/reference.err" "$tmp/actual.err"
}
cat >strsearchbuild.ache <<'EOF'
fn main() -> int {
    print(starts_with("hello", "he"))
    print(starts_with("hello", "lo"))
    print(starts_with("hello", ""))
    print(starts_with("", ""))
    print(starts_with("", "a"))
    print(starts_with("ab", "abc"))
    print(starts_with("abc", "abc"))
    print(starts_with("Hello", "he"))
    print(ends_with("hello", "lo"))
    print(ends_with("hello", "he"))
    print(ends_with("hello", ""))
    print(ends_with("", ""))
    print(ends_with("", "a"))
    print(ends_with("ab", "abc"))
    print(ends_with("abc", "abc"))
    print(ends_with("hello", "llo"))
    print(ends_with("hello", "xlo"))
    print(index_of_from("hello world", "o", 0))
    print(index_of_from("hello world", "o", 5))
    print(index_of_from("hello", "l", 2))
    print(index_of_from("hello", "l", 3))
    print(index_of_from("hello", "l", 4))
    print(index_of_from("hello", "", 0))
    print(index_of_from("hello", "", 5))
    print(index_of_from("", "", 0))
    print(index_of_from("", "a", 0))
    print(index_of_from("aaaa", "aa", 1))
    print(index_of_from("aaaa", "aa", 3))
    print(index_of_from("abc", "abcd", 0))
    print("[" + repeat("ab", 3) + "]")
    print("[" + repeat("ab", 1) + "]")
    print("[" + repeat("ab", 0) + "]")
    print("[" + repeat("ab", -1) + "]")
    print("[" + repeat("", 5) + "]")
    print("[" + repeat("", 9223372036854775807) + "]")
    print("[" + repeat("x", 5) + "]")
    print(len(repeat("abc", 1000)))
    print("[" + pad_left("42", 5, "0") + "]")
    print("[" + pad_left("42", 5, "ab") + "]")
    print("[" + pad_left("42", 2, "0") + "]")
    print("[" + pad_left("42", 1, "0") + "]")
    print("[" + pad_left("42", 0, "") + "]")
    print("[" + pad_left("42", -3, "") + "]")
    print("[" + pad_left("", 3, "xy") + "]")
    print("[" + pad_left("x", 1, "") + "]")
    print(len(pad_left("x", 1000, "ab")))
    print("[" + pad_right("42", 5, "0") + "]")
    print("[" + pad_right("42", 5, "ab") + "]")
    print("[" + pad_right("42", 2, "0") + "]")
    print("[" + pad_right("", 3, "xy") + "]")
    print("[" + pad_right("hi", 6, ".") + "]")
    print(parse_int("0"))
    print(parse_int("42"))
    print(parse_int("  -17  "))
    print(parse_int("+8"))
    print(parse_int("\t\n 123 \r"))
    print(parse_int("007"))
    print(parse_int("-0"))
    print(parse_int("9223372036854775807"))
    print(parse_int("-9223372036854775808"))
    print(parse_int("  +0009"))
    print(parse_int(str(-123)))
    print(starts_with(repeat("ab", 3), "aba"))
    print("[" + pad_left(str(parse_int("7")), 3, "0") + "]")
    print(index_of_from(repeat("ab", 4), "ba", 3))
    let s = "hello"
    print(starts_with(s, slice(s, 0, 2)))
    print(ends_with(s, slice(s, 3, 5)))
    if ends_with(s, "lo") { print("yes") } else { print("no") }
    return 0
}
EOF
strsearch_probe strsearchbuild
printf '1\n0\n1\n1\n0\n0\n1\n0\n1\n0\n1\n1\n0\n0\n1\n1\n0\n4\n7\n2\n3\n-1\n0\n5\n0\n-1\n1\n-1\n-1\n[ababab]\n[ab]\n[]\n[]\n[]\n[]\n[xxxxx]\n3000\n[00042]\n[aba42]\n[42]\n[42]\n[42]\n[42]\n[xyx]\n[x]\n1000\n[42000]\n[42aba]\n[42]\n[xyx]\n[hi....]\n0\n42\n-17\n8\n123\n7\n0\n9223372036854775807\n-9223372036854775808\n9\n-123\n1\n[007]\n3\n1\n1\nyes\n' \
    | cmp - "$tmp/actual.out"
echo "PASS native string search/build differential"
# Runtime traps print the C backend's exact message and
# exit 1, after whatever stdout already went out. An empty
# pad is reported before an over-large width, as in C.
while IFS='|' read -r name msg src; do
    printf '%s\n' "$src" >"strtrap-$name.ache"
    strsearch_probe "strtrap-$name" 1
    printf 'before\n' | cmp - "$tmp/actual.out"
    printf '%s\n' "$msg" | cmp - "$tmp/actual.err"
done <<'TRAP_EOF'
parse-empty|parse_int: invalid integer|fn main() -> int { print("before") print(parse_int("")) return 0 }
parse-sign|parse_int: invalid integer|fn main() -> int { print("before") print(parse_int("  +")) return 0 }
parse-trailing|parse_int: invalid integer|fn main() -> int { print("before") print(parse_int("12x")) return 0 }
parse-internal|parse_int: invalid integer|fn main() -> int { print("before") print(parse_int("1 2")) return 0 }
parse-over|parse_int: integer out of range|fn main() -> int { print("before") print(parse_int("9223372036854775808")) return 0 }
parse-under|parse_int: integer out of range|fn main() -> int { print("before") print(parse_int("-9223372036854775809")) return 0 }
parse-huge|parse_int: integer out of range|fn main() -> int { print("before") print(parse_int("99999999999999999999999999")) return 0 }
index-high|index_of_from out of bounds|fn main() -> int { print("before") print(index_of_from("hello", "l", 6)) return 0 }
index-neg|index_of_from out of bounds|fn main() -> int { print("before") print(index_of_from("hello", "l", -1)) return 0 }
index-empty|index_of_from out of bounds|fn main() -> int { print("before") print(index_of_from("", "", 1)) return 0 }
repeat-large|repeat: result too large|fn main() -> int { print("before") print(repeat("ab", 4611686018427387904)) return 0 }
repeat-max|repeat: result too large|fn main() -> int { print("before") print(repeat("a", 9223372036854775807)) return 0 }
pad-left-empty|pad_left: empty pad|fn main() -> int { print("before") print(pad_left("x", 5, "")) return 0 }
pad-right-empty|pad_right: empty pad|fn main() -> int { print("before") print(pad_right("", 1, "")) return 0 }
pad-left-large|pad_left: result too large|fn main() -> int { print("before") print(pad_left("x", 4611686018427387904, "ab")) return 0 }
pad-right-large|pad_right: result too large|fn main() -> int { print("before") print(pad_right("x", 4611686018427387904, "ab")) return 0 }
pad-left-empty-large|pad_left: empty pad|fn main() -> int { print("before") print(pad_left("x", 4611686018427387904, "")) return 0 }
pad-right-empty-large|pad_right: empty pad|fn main() -> int { print("before") print(pad_right("x", 4611686018427387904, "")) return 0 }
TRAP_EOF
echo "PASS native string search/build traps"
# path_join, path_dir, path_base, path_ext and path_stem match
# the C backend: pure '/' string work with no "." or ".."
# normalization, an absolute second argument replaces the
# first, trailing slashes trim before dir/base/ext/stem scan,
# repeated slashes before the base collapse in path_dir, and
# leading dots of the base name are not an extension.
cat >pathbuiltins.ache <<'EOF'
fn main() -> int {
    print("[" + path_join("a", "b") + "]")
    print("[" + path_join("a//", "b") + "]")
    print("[" + path_join("/", "b") + "]")
    print("[" + path_join("//", "b") + "]")
    print("[" + path_join("a", "/b") + "]")
    print("[" + path_join("", "b") + "]")
    print("[" + path_join("a", "") + "]")
    print("[" + path_join("a//", "") + "]")
    print("[" + path_join("/", "") + "]")
    print("[" + path_join("", "") + "]")
    print("[" + path_join("", "/") + "]")
    print("[" + path_join("a", "b/c") + "]")
    print("[" + path_join("a/b", "..") + "]")
    print("[" + path_join(".", "b") + "]")
    print("[" + path_join("a", ".") + "]")
    print("[" + path_join("//", "/x") + "]")
    print("[" + path_join("a", "b/") + "]")
    print("[" + path_join("/a/", "b") + "]")
    print("[" + path_dir("a/b.txt") + "]")
    print("[" + path_dir("b.txt") + "]")
    print("[" + path_dir("/b.txt") + "]")
    print("[" + path_dir("a/b/") + "]")
    print("[" + path_dir("a//b") + "]")
    print("[" + path_dir("/") + "]")
    print("[" + path_dir("//") + "]")
    print("[" + path_dir("") + "]")
    print("[" + path_dir("a/b/c") + "]")
    print("[" + path_dir("/a/b") + "]")
    print("[" + path_dir("a//") + "]")
    print("[" + path_dir("///a") + "]")
    print("[" + path_dir("a///b///") + "]")
    print("[" + path_base("a/b.txt") + "]")
    print("[" + path_base("a/b/") + "]")
    print("[" + path_base("/") + "]")
    print("[" + path_base("") + "]")
    print("[" + path_base("b.txt") + "]")
    print("[" + path_base("//a//") + "]")
    print("[" + path_base(".") + "]")
    print("[" + path_base("..") + "]")
    print("[" + path_ext("a/b.txt") + "]")
    print("[" + path_ext("a/b") + "]")
    print("[" + path_ext(".gitignore") + "]")
    print("[" + path_ext("a/.gitignore") + "]")
    print("[" + path_ext("..") + "]")
    print("[" + path_ext("a/..txt") + "]")
    print("[" + path_ext("a.tar.gz") + "]")
    print("[" + path_ext("a.") + "]")
    print("[" + path_ext(".a.b") + "]")
    print("[" + path_ext("a.b/c") + "]")
    print("[" + path_ext("a.b/c.d") + "]")
    print("[" + path_ext("x/y.z/") + "]")
    print("[" + path_ext("") + "]")
    print("[" + path_ext("/") + "]")
    print("[" + path_ext(".a") + "]")
    print("[" + path_stem("a/b.txt") + "]")
    print("[" + path_stem("a/b") + "]")
    print("[" + path_stem(".gitignore") + "]")
    print("[" + path_stem("a.tar.gz") + "]")
    print("[" + path_stem("a.") + "]")
    print("[" + path_stem(".a.b") + "]")
    print("[" + path_stem("..") + "]")
    print("[" + path_stem("") + "]")
    print("[" + path_stem("/") + "]")
    print("[" + path_stem("a.b/c") + "]")
    print("[" + path_stem("x/y.z/") + "]")
    print("[" + path_stem("..txt") + "]")
    print("[" + path_stem(".a") + "]")
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 pathbuiltins.ache pathbuiltins.bin
timeout 30 env -i PATH=/none ./pathbuiltins.bin >"$tmp/actual.out"
"$tmp/seed" check pathbuiltins.ache >/dev/null
"$tmp/seed" emit-c pathbuiltins.ache >"$tmp/pathbuiltins.c"
cc -O1 "$tmp/pathbuiltins.c" -o "$tmp/pathbuiltins.ref"
"$tmp/pathbuiltins.ref" >"$tmp/reference.out"
cmp "$tmp/reference.out" "$tmp/actual.out"
printf '[a/b]\n[a/b]\n[/b]\n[/b]\n[/b]\n[b]\n[a]\n[a]\n[/]\n[]\n[/]\n[a/b/c]\n[a/b/..]\n[./b]\n[a/.]\n[/x]\n[a/b/]\n[/a/b]\n[a]\n[]\n[/]\n[a]\n[a]\n[/]\n[/]\n[]\n[a/b]\n[/a]\n[]\n[/]\n[a]\n[b.txt]\n[b]\n[]\n[]\n[b.txt]\n[a]\n[.]\n[..]\n[.txt]\n[]\n[]\n[]\n[]\n[]\n[.gz]\n[.]\n[.b]\n[]\n[.d]\n[.z]\n[]\n[]\n[]\n[b]\n[b]\n[.gitignore]\n[a.tar]\n[a]\n[.a]\n[..]\n[]\n[]\n[c]\n[y]\n[..txt]\n[.a]\n' \
    | cmp - "$tmp/actual.out"
echo "PASS native path_join path_dir path_base path_ext path_stem differential"
# env_get and env_has match the C backend's getenv wrappers: a
# missing name reads as "" and false without trapping, a
# set-but-empty value reads as "" and true, and a value may
# itself contain '='. now_ms is wall-clock epoch milliseconds,
# monotonic_ms never goes backwards, and sleep_ms waits at
# least roughly the requested time (lower bound only, since
# scheduling may overshoot). The clock values themselves cannot
# be pinned, so both binaries must print the same properties.
cat >envtime.ache <<'EOF'
fn main() -> int {
    print("[" + env_get("ACHE_NATIVE_SET") + "]")
    print(env_has("ACHE_NATIVE_SET"))
    print(len(env_get("ACHE_NATIVE_EMPTY")))
    print(env_has("ACHE_NATIVE_EMPTY"))
    print(len(env_get("ACHE_NATIVE_MISSING_XYZ")))
    print(env_has("ACHE_NATIVE_MISSING_XYZ"))
    print("[" + env_get("ACHE_NATIVE_EQ") + "]")
    print(env_has("ACHE_NATIVE"))
    print(env_has("ACHE_NATIVE_SETX"))
    print(len(env_get("")))
    print(env_has(""))
    print(now_ms() > 1700000000000)
    let a = monotonic_ms()
    sleep_ms(30)
    let b = monotonic_ms()
    print(b >= a)
    print(b - a >= 10)
    sleep_ms(0)
    print(now_ms() >= now_ms() - 1000)
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 envtime.ache envtime.bin
timeout 30 env -i PATH=/none ACHE_NATIVE_SET=hello ACHE_NATIVE_EMPTY= \
    ACHE_NATIVE_EQ=a=b ./envtime.bin >"$tmp/actual.out"
"$tmp/seed" check envtime.ache >/dev/null
"$tmp/seed" emit-c envtime.ache >"$tmp/envtime.c"
cc -O1 "$tmp/envtime.c" -o "$tmp/envtime.ref"
timeout 30 env -i PATH=/none ACHE_NATIVE_SET=hello ACHE_NATIVE_EMPTY= \
    ACHE_NATIVE_EQ=a=b "$tmp/envtime.ref" >"$tmp/reference.out"
cmp "$tmp/reference.out" "$tmp/actual.out"
printf '[hello]\n1\n0\n1\n0\n0\n[a=b]\n0\n0\n0\n0\n1\n1\n1\n1\n' \
    | cmp - "$tmp/actual.out"
echo "PASS native env_get env_has now_ms monotonic_ms sleep_ms differential"
# A negative sleep traps with the C backend's exact message and
# exit code, before sleeping.
cat >sleepneg.ache <<'EOF'
fn main() -> int {
    sleep_ms(0 - 1)
    print("unreachable")
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 sleepneg.ache sleepneg.bin
status=0
timeout 30 env -i PATH=/none ./sleepneg.bin \
    >"$tmp/actual.out" 2>"$tmp/actual.err" || status=$?
[[ $status == 1 && ! -s "$tmp/actual.out" ]]
printf 'sleep_ms: negative duration\n' | cmp - "$tmp/actual.err"
"$tmp/seed" emit-c sleepneg.ache >"$tmp/sleepneg.c"
cc -O1 "$tmp/sleepneg.c" -o "$tmp/sleepneg.ref"
status=0
"$tmp/sleepneg.ref" >"$tmp/reference.out" 2>"$tmp/reference.err" \
    || status=$?
[[ $status == 1 ]]
cmp "$tmp/reference.out" "$tmp/actual.out"
cmp "$tmp/reference.err" "$tmp/actual.err"
echo "PASS native sleep_ms negative duration trap"
# Wrong-arity calls reject cleanly (rc 1, no output), as the
# checker rejects them, instead of reading unset registers.
while IFS='|' read -r name src; do
    printf '%s\n' "$src" >arity.ache
    status=0
    timeout 30 env -i PATH=/none ./N3 arity.ache arity.unsupported \
        </dev/null >"$tmp/out" 2>"$tmp/err" || status=$?
    [[ $status == 1 && ! -e arity.unsupported && ! -s "$tmp/out" ]]
    grep -Eq "wrong argument count for '$name'$" "$tmp/err"
    if "$tmp/seed" check arity.ache </dev/null >/dev/null 2>&1; then
        echo "seed checker accepted wrong-arity $name"
        exit 1
    fi
done <<'EOF'
len|fn main() -> int { print(len()) return 0 }
len|fn main() -> int { print(len("a", "b")) return 0 }
push|fn main() -> int { let mut a = [1] push(a) return 0 }
index_of|fn main() -> int { print(index_of("a")) return 0 }
last_index_of|fn main() -> int { print(last_index_of("a")) return 0 }
count|fn main() -> int { print(count("a", "b", "c")) return 0 }
replace|fn main() -> int { print(replace("a", "b")) return 0 }
lower|fn main() -> int { print(lower("a", "b")) return 0 }
upper|fn main() -> int { print(upper("a", "b")) return 0 }
upper|fn main() -> int { print(upper()) return 0 }
trim|fn main() -> int { print(trim()) return 0 }
trim|fn main() -> int { print(trim("a", "b")) return 0 }
trim_chars|fn main() -> int { print(trim_chars("a")) return 0 }
trim_chars|fn main() -> int { print(trim_chars("a", "b", "c")) return 0 }
is_alpha|fn main() -> int { print(is_alpha()) return 0 }
is_alpha|fn main() -> int { print(is_alpha(65, 66)) return 0 }
is_space|fn main() -> int { print(is_space()) return 0 }
is_space|fn main() -> int { print(is_space(32, 9)) return 0 }
path_join|fn main() -> int { print(path_join("a")) return 0 }
path_join|fn main() -> int { print(path_join("a", "b", "c")) return 0 }
path_dir|fn main() -> int { print(path_dir()) return 0 }
path_dir|fn main() -> int { print(path_dir("a", "b")) return 0 }
path_base|fn main() -> int { print(path_base()) return 0 }
path_base|fn main() -> int { print(path_base("a", "b")) return 0 }
path_ext|fn main() -> int { print(path_ext()) return 0 }
path_ext|fn main() -> int { print(path_ext("a", "b")) return 0 }
path_stem|fn main() -> int { print(path_stem()) return 0 }
path_stem|fn main() -> int { print(path_stem("a", "b")) return 0 }
env_get|fn main() -> int { print(env_get()) return 0 }
env_get|fn main() -> int { print(env_get("a", "b")) return 0 }
env_has|fn main() -> int { print(env_has()) return 0 }
env_has|fn main() -> int { print(env_has("a", "b")) return 0 }
now_ms|fn main() -> int { print(now_ms(1)) return 0 }
monotonic_ms|fn main() -> int { print(monotonic_ms(1)) return 0 }
sleep_ms|fn main() -> int { sleep_ms() return 0 }
sleep_ms|fn main() -> int { sleep_ms(1, 2) return 0 }
split|fn main() -> int { print(len(split(""))) return 0 }
arg_count|fn main() -> int { print(arg_count(1)) return 0 }
print|fn main() -> int { print() return 0 }
exit|fn main() -> int { exit() return 0 }
slice|fn main() -> int { print(slice("abc", 1)) return 0 }
byte_at|fn main() -> int { print(byte_at("a")) return 0 }
contains|fn main() -> int { print(contains("a")) return 0 }
starts_with|fn main() -> int { print(starts_with("a")) return 0 }
ends_with|fn main() -> int { print(ends_with("a", "b", "c")) return 0 }
index_of_from|fn main() -> int { print(index_of_from("a", "b")) return 0 }
repeat|fn main() -> int { print(repeat("a")) return 0 }
pad_left|fn main() -> int { print(pad_left("a", 5)) return 0 }
pad_right|fn main() -> int { print(pad_right("a", 5, "0", "x")) return 0 }
parse_int|fn main() -> int { print(parse_int()) return 0 }
parse_int|fn main() -> int { print(parse_int("1", "2")) return 0 }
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
    grep -Eq "argument type mismatch in call to '$name'$" "$tmp/err"
    if "$tmp/seed" check kind.ache </dev/null >/dev/null 2>&1; then
        echo "seed checker accepted wrong-kind $name"
        exit 1
    fi
done <<'KIND_EOF'
index_of|fn main() -> int { print(index_of("hello", 65)) return 0 }
index_of|fn main() -> int { print(index_of("hello", true)) return 0 }
contains|fn main() -> int { print(contains("hello", 65)) return 0 }
contains|fn main() -> int { print(contains([1, 2], "a")) return 0 }
index_of|fn main() -> int { print(index_of(["a"], 65)) return 0 }
last_index_of|fn main() -> int { print(last_index_of(65, "a")) return 0 }
count|fn main() -> int { print(count([1, 2], true)) return 0 }
replace|fn main() -> int { print(replace("aaa", 65, "b")) return 0 }
replace|fn main() -> int { print(replace("aaa", "a", 66)) return 0 }
upper|fn main() -> int { print(upper(65)) return 0 }
upper|fn main() -> int { print(upper(true)) return 0 }
trim|fn main() -> int { print(trim(65)) return 0 }
trim_chars|fn main() -> int { print(trim_chars(65, "a")) return 0 }
trim_chars|fn main() -> int { print(trim_chars("aaa", 65)) return 0 }
is_alpha|fn main() -> int { print(is_alpha("a")) return 0 }
is_alpha|fn main() -> int { print(is_alpha(true)) return 0 }
is_space|fn main() -> int { print(is_space(" ")) return 0 }
is_space|fn main() -> int { print(is_space(1.5)) return 0 }
starts_with|fn main() -> int { print(starts_with(65, "a")) return 0 }
starts_with|fn main() -> int { print(starts_with("a", true)) return 0 }
ends_with|fn main() -> int { print(ends_with("a", 65)) return 0 }
index_of_from|fn main() -> int { print(index_of_from(65, "b", 0)) return 0 }
index_of_from|fn main() -> int { print(index_of_from("a", "b", "0")) return 0 }
repeat|fn main() -> int { print(repeat(65, 2)) return 0 }
repeat|fn main() -> int { print(repeat("a", "b")) return 0 }
pad_left|fn main() -> int { print(pad_left("a", "5", "0")) return 0 }
pad_left|fn main() -> int { print(pad_left("a", 5, 65)) return 0 }
pad_right|fn main() -> int { print(pad_right(65, 5, "0")) return 0 }
parse_int|fn main() -> int { print(parse_int(65)) return 0 }
parse_int|fn main() -> int { print(parse_int(true)) return 0 }
path_join|fn main() -> int { print(path_join(65, "b")) return 0 }
path_join|fn main() -> int { print(path_join("a", 65)) return 0 }
path_join|fn main() -> int { print(path_join(true, "b")) return 0 }
path_dir|fn main() -> int { print(path_dir(65)) return 0 }
path_base|fn main() -> int { print(path_base(65)) return 0 }
path_ext|fn main() -> int { print(path_ext(true)) return 0 }
path_stem|fn main() -> int { print(path_stem(1.5)) return 0 }
env_get|fn main() -> int { print(env_get(65)) return 0 }
env_get|fn main() -> int { print(env_get(true)) return 0 }
env_has|fn main() -> int { print(env_has(65)) return 0 }
sleep_ms|fn main() -> int { sleep_ms("x") return 0 }
sleep_ms|fn main() -> int { sleep_ms(1.5) return 0 }
KIND_EOF
echo "PASS native string kind rejections"
# sleep_ms returns void, so using its value rejects cleanly
# instead of reading whatever the runtime left in rax.
printf '%s\n' 'fn main() -> int { print(sleep_ms(0)) return 0 }' \
    >voidsleep.ache
status=0
timeout 30 env -i PATH=/none ./N3 voidsleep.ache voidsleep.unsupported \
    </dev/null >"$tmp/out" 2>"$tmp/err" || status=$?
[[ $status == 1 && ! -e voidsleep.unsupported && ! -s "$tmp/out" ]]
grep -Eq "cannot print this type with 'print'$" "$tmp/err"
if "$tmp/seed" check voidsleep.ache </dev/null >/dev/null 2>&1; then
    echo "seed checker accepted print(sleep_ms(0))"
    exit 1
fi
echo "PASS native sleep_ms void rejection"
# Maps: the example must match its expected output, and each probe
# below must match the seed C backend byte for byte (stdout, stderr
# and exit status). len(map) is not in the language, so map_len is
# the only length probe.
timeout 30 env -i PATH=/none ./N3 maps.ache maps.bin
timeout 30 env -i PATH=/none ./maps.bin >"$tmp/actual.out" 2>"$tmp/actual.err"
cmp "$tmp/actual.out" "$root/tests/maps.expected"
[[ ! -s "$tmp/actual.err" ]]
echo "PASS native maps example"
run_probe() {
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
run_probe mapbasic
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
run_probe mapkeys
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
run_probe mapgrow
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
run_probe mapvalues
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
run_probe mapmiss 1
[[ $probe_status == 1 ]]
printf '1\nbefore\n' | cmp - "$tmp/actual.out"
printf 'key not found: nope\n' | cmp - "$tmp/actual.err"
echo "PASS native map_get miss"
# Unsupported map shapes must reject at compile time: rc 1, no
# output file, and the seed checker's diagnostic byte for byte:
# the grafted checker decides legality before lowering.
# That includes len(map) and map_set used as a value: map_set is
# void, statement position only.
map_reject() {
    seed_reject "$1.ache"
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
# Globals mixing a struct value with maps and arrays.
timeout 30 env -i PATH=/none ./N3 globals.ache globals.bin
timeout 30 env -i PATH=/none ./globals.bin >"$tmp/actual.out" 2>"$tmp/actual.err"
cmp "$tmp/actual.out" "$root/tests/globals.expected"
[[ ! -s "$tmp/actual.err" ]]
echo "PASS native globals example"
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
# output file, and the seed checker's diagnostic byte for byte:
# the grafted checker decides legality before lowering.
# Every case here is already rejected by the checker -- unknown
# field, wrong
# construction arity or field kind, print(struct), struct ==
# struct, writing through an immutable binding, and an array of
# structs (array elements are int or string only).
struct_reject() {
    seed_reject "$1.ache"
}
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
for name in srej-unknown-field srej-arity-few \
            srej-arity-many srej-kind srej-kind-nested \
            srej-print srej-compare srej-immutable \
            srej-immutable-nested srej-array; do
    struct_reject "$name"
done
echo "PASS native struct rejections"
# Enums and match: the int-match example must match its expected
# output, and each probe below must match the seed C backend byte
# for byte (stdout, stderr and exit status). Enum payloads are
# int, float, bool or string, as in the checker; struct/enum
# payloads are checker rejections, covered below. The enums and
# types examples declare float payloads and compile whole now.
timeout 30 env -i PATH=/none ./N3 match.ache match.bin
timeout 30 env -i PATH=/none ./match.bin >"$tmp/actual.out" 2>"$tmp/actual.err"
cmp "$tmp/actual.out" "$root/tests/match.expected"
[[ ! -s "$tmp/actual.err" ]]
echo "PASS native match example"
for name in enums types; do
    timeout 30 env -i PATH=/none ./N3 "$name.ache" "$name.bin"
    timeout 30 env -i PATH=/none "./$name.bin" >"$tmp/actual.out" 2>"$tmp/actual.err"
    cmp "$tmp/actual.out" "$root/tests/$name.expected"
    [[ ! -s "$tmp/actual.err" ]]
done
echo "PASS native enums and types examples"
enum_probe() {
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
# Int, string and bool payloads plus a no-payload variant:
# match binding, (_) to ignore a payload, a wildcard arm, a
# binder shadowing a local, and the same binder name reused
# across arms with different payload types.
cat >enumbasic.ache <<'EOF'
enum Msg {
    Num(int),
    Name(string),
    Flag(bool),
    Empty
}
fn describe(m: Msg) -> string {
    return match m {
        Msg.Num(n) => "num",
        Msg.Name(s) => s,
        Msg.Flag(b) => "flag",
        Msg.Empty => "empty"
    }
}
fn main() {
    print(describe(Msg.Num(42)))
    print(describe(Msg.Name("hi")))
    print(describe(Msg.Flag(true)))
    print(describe(Msg.Empty))
    let m = Msg.Num(-7)
    print(match m {
        Msg.Num(n) => n * 2,
        _ => 0
    })
    print(match Msg.Name("x") {
        Msg.Name(_) => 1,
        _ => 2
    })
    print(match Msg.Flag(true) {
        Msg.Flag(b) => b,
        _ => false
    })
    print(match Msg.Flag(false) {
        Msg.Flag(b) => b,
        _ => true
    })
    print(match Msg.Name("hello") {
        Msg.Name(s) => len(s),
        _ => 0
    })
    print(match Msg.Name("ab") {
        Msg.Name(s) => s + s,
        _ => "none"
    })
    let n = 100
    print(match Msg.Num(5) {
        Msg.Num(n) => n,
        _ => 0
    })
    print(n)
    print(match Msg.Empty {
        Msg.Num(n) => n,
        Msg.Name(n) => len(n),
        _ => 7
    })
}
EOF
enum_probe enumbasic
# == and !=: same variant with equal and unequal payloads,
# different variants, no-payload against payload, string
# payloads compared by value ("a" + "b" against "ab"), bool
# payloads, and equality through copies and reassignment.
cat >enumeq.ache <<'EOF'
enum Msg {
    Num(int),
    Name(string),
    Flag(bool),
    Empty
}
fn main() {
    print(Msg.Num(2) == Msg.Num(2))
    print(Msg.Num(2) == Msg.Num(3))
    print(Msg.Num(2) != Msg.Num(3))
    print(Msg.Num(2) == Msg.Empty)
    print(Msg.Empty == Msg.Empty)
    print(Msg.Empty != Msg.Num(0))
    print(Msg.Name("ab") == Msg.Name("a" + "b"))
    print(Msg.Name("ab") == Msg.Name("ac"))
    print(Msg.Name("") == Msg.Name(""))
    print(Msg.Flag(true) == Msg.Flag(true))
    print(Msg.Flag(true) == Msg.Flag(false))
    print(Msg.Flag(true) != Msg.Flag(false))
    let mut a = Msg.Name("first")
    let mut b = a
    print(a == b)
    b = Msg.Name("second")
    print(a == b)
    print(a != b)
    b = a
    print(a == b)
}
EOF
enum_probe enumeq
# Enum parameter, return and globals; match returning a
# string, a struct and an enum; a nested match; a match as
# another match's scrutinee; the scrutinee evaluated exactly
# once (calls stays 1); variant names scoped per enum
# (Shape.Circle against Color.Circle); and a state machine
# reassigning an enum in a loop.
cat >enumflow.ache <<'EOF'
struct Pt {
    x: int,
    y: int
}
enum Shape {
    Circle(int),
    Square(int),
    Point
}
enum Color {
    Circle(string),
    Square
}
let mut current = Shape.Point
let mut label = Color.Square
fn bump(s: Shape) -> Shape {
    return match s {
        Shape.Circle(r) => Shape.Circle(r + 1),
        Shape.Square(side) => Shape.Square(side + 1),
        Shape.Point => Shape.Circle(1)
    }
}
fn to_pt(s: Shape) -> Pt {
    return match s {
        Shape.Circle(r) => Pt(r, r),
        Shape.Square(side) => Pt(side, 0),
        Shape.Point => Pt(0, 0)
    }
}
fn area2(s: Shape) -> int {
    return match s {
        Shape.Circle(r) => match r {
            0 => 0,
            1 => 3,
            _ => 3 * r * r
        },
        Shape.Square(side) => side * side,
        Shape.Point => 0
    }
}
let mut calls = 0
fn next_shape() -> Shape {
    calls += 1
    return Shape.Square(5)
}
fn pick(flag: bool) -> Shape {
    if flag { return Shape.Circle(2) }
    return Shape.Point
}
fn main() {
    print(area2(Shape.Circle(0)))
    print(area2(Shape.Circle(1)))
    print(area2(Shape.Circle(2)))
    print(area2(Shape.Square(3)))
    print(area2(Shape.Point))
    current = bump(current)
    print(area2(current))
    current = bump(current)
    print(area2(current))
    let p = to_pt(Shape.Circle(4))
    print(p.x)
    print(p.y)
    let q = to_pt(Shape.Point)
    print(q.x + q.y)
    print(match next_shape() {
        Shape.Circle(r) => r,
        Shape.Square(side) => side,
        Shape.Point => 0
    })
    print(calls)
    print(area2(pick(true)))
    print(area2(pick(false)))
    print(match match Shape.Circle(3) {
        Shape.Circle(r) => Shape.Square(r),
        _ => Shape.Point
    } {
        Shape.Circle(r) => r,
        Shape.Square(side) => side * 10,
        Shape.Point => 0
    })
    label = Color.Circle("red")
    print(match label {
        Color.Circle(name) => name,
        Color.Square => "none"
    })
    print(match Color.Square {
        Color.Circle(name) => name,
        Color.Square => "none"
    })
    let mut state = Color.Circle("start")
    let mut i = 0
    while i < 3 {
        state = match state {
            Color.Circle(s) => Color.Circle(s + "!"),
            Color.Square => Color.Circle("restart")
        }
        i += 1
    }
    print(match state {
        Color.Circle(s) => s,
        Color.Square => "none"
    })
}
EOF
enum_probe enumflow
# Literal match: int (including a negative pattern and the
# int64 maximum), string (including the empty string and a
# dynamically built scrutinee evaluated once), and bool,
# exhaustive with true/false arms and no wildcard.
cat >matchlit.ache <<'EOF'
let mut calls = 0
fn word() -> string {
    calls += 1
    return "a" + "b"
}
fn grade(score: int) -> string {
    return match score {
        100 => "perfect",
        0 => "zero",
        _ => "somewhere in between"
    }
}
fn main() {
    print(grade(100))
    print(grade(0))
    print(grade(55))
    print(match -5 {
        -5 => 1,
        0 => 2,
        _ => 3
    })
    print(match 9223372036854775807 {
        9223372036854775807 => 1,
        _ => 2
    })
    print(match "ab" {
        "a" => 1,
        "ab" => 2,
        _ => 3
    })
    print(match word() {
        "ab" => 2,
        _ => 3
    })
    print(calls)
    print(match "" {
        "" => 1,
        _ => 2
    })
    print(match true {
        true => 10,
        false => 20
    })
    print(match false {
        true => 10,
        false => 20
    })
    print(match 1 < 2 {
        true => "yes",
        false => "no"
    })
}
EOF
enum_probe matchlit
# A single-variant enum matched exhaustively without a
# wildcard, a wildcard-only match, ten variants matched by
# tag, and int64 extreme payloads.
cat >enumtags.ache <<'EOF'
enum Only {
    One(int)
}
enum Big {
    V0, V1, V2, V3, V4, V5, V6, V7, V8, V9(int)
}
fn tag(b: Big) -> int {
    return match b {
        Big.V0 => 0,
        Big.V1 => 1,
        Big.V2 => 2,
        Big.V3 => 3,
        Big.V4 => 4,
        Big.V5 => 5,
        Big.V6 => 6,
        Big.V7 => 7,
        Big.V8 => 8,
        Big.V9(n) => n
    }
}
fn main() {
    print(match Only.One(5) {
        Only.One(n) => n
    })
    print(match Only.One(5) {
        _ => 9
    })
    print(tag(Big.V0))
    print(tag(Big.V1))
    print(tag(Big.V7))
    print(tag(Big.V8))
    print(tag(Big.V9(9223372036854775807)))
    print(tag(Big.V9(-9223372036854775807 - 1)))
    print(Big.V3 == Big.V3)
    print(Big.V3 == Big.V4)
    print(Big.V9(1) == Big.V9(1))
}
EOF
enum_probe enumtags
# Copy semantics. A struct payload is not in the language
# (the checker rejects it; see the rejections below), and a
# match binder is immutable, so a payload field cannot be
# mutated through a binder. What can be probed: reassigning
# a copied enum leaves the original alone, mutating a struct
# returned by a match, and mutating the enum field of a
# copied struct leaves the original struct's field alone.
cat >enumcopy.ache <<'EOF'
struct Pt {
    x: int,
    y: int
}
enum E {
    Num(int),
    Name(string),
    Empty
}
struct Box {
    v: E,
    n: int
}
fn main() {
    let mut a = E.Name("first")
    let mut b = a
    b = E.Name("second")
    print(match a {
        E.Name(s) => s,
        _ => "other"
    })
    print(match b {
        E.Name(s) => s,
        _ => "other"
    })
    let mut e = E.Num(7)
    let mut f = e
    f = E.Num(8)
    print(match e {
        E.Num(n) => n,
        _ => 0
    })
    print(match f {
        E.Num(n) => n,
        _ => 0
    })
    let mut p = Pt(1, 2)
    let mut q = p
    q.x = 99
    print(p.x)
    print(q.x)
    let mut r = match E.Num(3) {
        E.Num(n) => Pt(n, n * 2),
        E.Name(s) => Pt(len(s), 0),
        E.Empty => Pt(0, 0)
    }
    r.x = 99
    print(r.x)
    print(r.y)
    print(match E.Num(3) {
        E.Num(n) => n,
        _ => 0
    })
    let mut box = Box(E.Num(4), 1)
    print(match box.v {
        E.Num(n) => n + box.n,
        _ => 0
    })
    let mut dup = box
    dup.v = E.Num(9)
    dup.n = 2
    print(match box.v {
        E.Num(n) => n,
        _ => 0
    })
    print(box.n)
    print(match dup.v {
        E.Num(n) => n,
        _ => 0
    })
    print(dup.n)
}
EOF
enum_probe enumcopy
# An enum may take a builtin name: len("hi") stays the builtin
# while len.A(3) constructs. A local named like an enum shadows
# it for field reads, but variant construction and patterns
# still resolve to the enum, as in the checker.
cat >enumshadow.ache <<'EOF'
enum len { A(int), B }
struct S { B: int }
enum E { A(int), B }
fn main() {
    print(len("hi"))
    print(match len.A(3) { len.A(v) => v, len.B => 0 })
    let E = S(7)
    print(E.B)
    print(match E.A(3) { E.A(v) => v, E.B => 0 })
}
EOF
enum_probe enumshadow
# Equality snapshots the left operand before the right side
# runs, and a struct argument copies before later arguments
# can mutate the source.
cat >enumflip.ache <<'EOF'
enum E { A(int), B(int) }
struct P { x: int }
let mut e = E.A(1)
let mut g = P(1)
fn flip() -> E { e = E.B(2) return E.A(1) }
fn bump() -> int { g.x = 2 return 0 }
fn f(p: P, n: int) -> int { return p.x }
fn main() {
    print(e == flip())
    print(f(g, bump()))
}
EOF
enum_probe enumflip
echo "PASS native enum/match probes against C reference"
# Unsupported or invalid enum/match shapes must reject at compile
# time: rc 1, no output file, and the seed checker's
# diagnostic byte for byte. These are checker rejections.
# Non-exhaustive match is a
# checker rejection, not a subset limit.
enum_reject() {
    seed_reject "$1.ache"
}
# Checker rejections: struct/enum payload, unknown variant in a
# constructor and in a pattern, a pattern from a different enum,
# wrong payload kind, wrong payload arity in constructors and
# patterns, print(enum), enum arithmetic and ordering, comparing
# or assigning different enum types, non-exhaustive match on
# enum/int/bool/string, a wildcard arm that is not last, a
# duplicate arm, arms of different types, and assigning to a
# match binder.
cat >rej-enum-struct-payload.ache <<'EOF'
struct Point {
    x: int,
    y: int
}
enum E {
    P(Point),
    Empty
}
fn main() {
    print(1)
}
EOF
cat >rej-enum-enum-payload.ache <<'EOF'
enum Inner {
    A(int),
    B
}
enum Outer {
    Wrap(Inner),
    Empty
}
fn main() {
    print(1)
}
EOF
cat >rej-enum-unknown-variant.ache <<'EOF'
enum E {
    Num(int),
    Empty
}
fn main() {
    let e = E.Nope(1)
    print(1)
}
EOF
cat >rej-match-unknown-variant.ache <<'EOF'
enum E {
    Num(int),
    Empty
}
fn main() {
    print(match E.Num(1) {
        E.Nope(n) => n,
        _ => 0
    })
}
EOF
cat >rej-match-wrong-enum.ache <<'EOF'
enum E {
    Num(int),
    Empty
}
enum F {
    Num(int),
    Empty
}
fn main() {
    print(match E.Num(1) {
        F.Num(n) => n,
        _ => 0
    })
}
EOF
cat >rej-enum-payload-string-for-int.ache <<'EOF'
enum E {
    Num(int),
    Name(string),
    Empty
}
fn main() {
    let e = E.Num("hi")
    print(1)
}
EOF
cat >rej-enum-payload-int-for-string.ache <<'EOF'
enum E {
    Num(int),
    Name(string),
    Empty
}
fn main() {
    let e = E.Name(3)
    print(1)
}
EOF
cat >rej-enum-arity-missing.ache <<'EOF'
enum E {
    Num(int),
    Empty
}
fn main() {
    let e = E.Num()
    print(1)
}
EOF
cat >rej-enum-arity-extra.ache <<'EOF'
enum E {
    Num(int),
    Empty
}
fn main() {
    let e = E.Num(1, 2)
    print(1)
}
EOF
cat >rej-enum-arity-nopayload.ache <<'EOF'
enum E {
    Num(int),
    Empty
}
fn main() {
    let e = E.Empty(1)
    print(1)
}
EOF
cat >rej-enum-bare-payload.ache <<'EOF'
enum E {
    Num(int),
    Empty
}
fn main() {
    let e = E.Num
    print(1)
}
EOF
cat >rej-match-pattern-bare.ache <<'EOF'
enum E {
    Num(int),
    Empty
}
fn main() {
    print(match E.Num(1) {
        E.Num => 1,
        E.Empty => 0
    })
}
EOF
cat >rej-match-pattern-binder.ache <<'EOF'
enum E {
    Num(int),
    Empty
}
fn main() {
    print(match E.Empty {
        E.Num(n) => n,
        E.Empty(x) => x
    })
}
EOF
cat >rej-match-pattern-two-binders.ache <<'EOF'
enum E {
    Num(int),
    Empty
}
fn main() {
    print(match E.Num(1) {
        E.Num(a, b) => a + b,
        E.Empty => 0
    })
}
EOF
cat >rej-enum-print.ache <<'EOF'
enum E {
    Num(int),
    Empty
}
fn main() {
    let e = E.Num(1)
    print(e)
}
EOF
cat >rej-enum-arith.ache <<'EOF'
enum E {
    Num(int),
    Empty
}
fn main() {
    let e = E.Num(1)
    print(e + 1)
}
EOF
cat >rej-enum-order.ache <<'EOF'
enum E {
    Num(int),
    Empty
}
fn main() {
    print(E.Num(1) < E.Num(2))
}
EOF
cat >rej-enum-eq-different.ache <<'EOF'
enum E {
    Num(int),
    Empty
}
enum F {
    Num(int),
    Empty
}
fn main() {
    print(E.Num(1) == F.Num(1))
}
EOF
cat >rej-enum-assign-different.ache <<'EOF'
enum E {
    Num(int),
    Empty
}
enum F {
    Num(int),
    Empty
}
fn main() {
    let mut e = E.Num(1)
    e = F.Num(2)
    print(1)
}
EOF
cat >rej-match-nonexhaustive-enum.ache <<'EOF'
enum E {
    Num(int),
    Name(string),
    Empty
}
fn main() {
    print(match E.Num(1) {
        E.Num(n) => n,
        E.Empty => 0
    })
}
EOF
cat >rej-match-nonexhaustive-int.ache <<'EOF'
fn main() {
    print(match 1 {
        1 => 10,
        2 => 20
    })
}
EOF
cat >rej-match-nonexhaustive-bool.ache <<'EOF'
fn main() {
    print(match true {
        true => 10
    })
}
EOF
cat >rej-match-nonexhaustive-string.ache <<'EOF'
fn main() {
    print(match "a" {
        "a" => 10,
        "b" => 20
    })
}
EOF
cat >rej-match-wildcard-not-last.ache <<'EOF'
enum E {
    Num(int),
    Empty
}
fn main() {
    print(match E.Num(1) {
        _ => 0,
        E.Num(n) => n
    })
}
EOF
cat >rej-match-duplicate-arm.ache <<'EOF'
enum E {
    Num(int),
    Empty
}
fn main() {
    print(match E.Num(1) {
        E.Num(n) => n,
        E.Num(m) => m,
        E.Empty => 0
    })
}
EOF
cat >rej-match-arm-types.ache <<'EOF'
enum E {
    Num(int),
    Empty
}
fn main() {
    print(match E.Num(1) {
        E.Num(n) => n,
        E.Empty => "none"
    })
}
EOF
cat >rej-match-binder-assign.ache <<'EOF'
enum E {
    Num(int),
    Empty
}
fn main() {
    print(match E.Num(1) {
        E.Num(n) => n = 2,
        E.Empty => 0
    })
}
EOF
for name in rej-enum-struct-payload rej-enum-enum-payload rej-enum-unknown-variant \
            rej-match-unknown-variant rej-match-wrong-enum rej-enum-payload-string-for-int \
            rej-enum-payload-int-for-string rej-enum-arity-missing rej-enum-arity-extra \
            rej-enum-arity-nopayload rej-enum-bare-payload rej-match-pattern-bare \
            rej-match-pattern-binder rej-match-pattern-two-binders rej-enum-print \
            rej-enum-arith rej-enum-order rej-enum-eq-different \
            rej-enum-assign-different rej-match-nonexhaustive-enum rej-match-nonexhaustive-int \
            rej-match-nonexhaustive-bool rej-match-nonexhaustive-string rej-match-wildcard-not-last \
            rej-match-duplicate-arm rej-match-arm-types rej-match-binder-assign; do
    enum_reject "$name"
done
echo "PASS native enum/match rejections"

# Float fields and payloads, float match patterns, and the
# bool/int distinction the merged kinds keep: a bool pattern,
# payload, field or arm is kind 6, never int kind 1. An enum may
# take a reserved name (sort, copy) while the builtin call of
# the same name still dispatches to the builtin where the subset
# implements it (copy here; len above).
cat >structfloat.ache <<'EOF'
struct G {
    f: float,
    b: bool
}
fn main() {
    let mut g = G(1.5, true)
    g.f += 0.5
    print(g.f)
    print(g.b)
    let h = g
    print(h.f)
}
EOF
struct_probe structfloat
cat >enumfloat.ache <<'EOF'
enum E {
    Real(float),
    Flag(bool),
    Empty
}
fn main() {
    print(match E.Real(1.5) {
        E.Real(x) => x,
        E.Flag(b) => 0.0,
        E.Empty => 2.5
    })
    print(E.Real(1.5) == E.Real(1.5))
    print(E.Real(parse_float("nan")) == E.Real(parse_float("nan")))
    print(E.Real(parse_float("nan")) != E.Real(parse_float("nan")))
    print(E.Flag(true) == E.Flag(false))
    print(match 1.5 { 1.5 => 1, _ => 2 })
    print(match -0.0 { 0.0 => 1, _ => 2 })
    print(match parse_float("nan") { 0.0 => 1, _ => 2 })
    print(match 2.5 { _ => 7 })
    print(match true { true => 1, false => 2 })
}
EOF
enum_probe enumfloat
cat >enumreserved.ache <<'EOF'
enum sort { A(int), B }
enum copy { A(int), B }
fn main() {
    print(match sort.A(3) { sort.A(v) => v, sort.B => 0 })
    let a = [1, 2]
    let b = copy(a)
    print(len(b))
    print(match copy.A(4) { copy.A(v) => v, copy.B => 0 })
}
EOF
enum_probe enumreserved
echo "PASS native float and reserved-name enum probes"
# Checker rejections the merged kinds must keep: bool/int
# pattern, payload, field and arm mismatches, a wildcard match
# on a struct, map, array or void scrutinee (the lone _ does
# not bypass the scrutinee kind guard), reserved struct and
# binder names, an out-of-range int match pattern, and copy()
# of a struct or enum value.
cat >rej-match-bool-int-pattern.ache <<'EOF'
fn main() { print(match true { 1 => 1, _ => 2 }) }
EOF
cat >rej-match-int-bool-pattern.ache <<'EOF'
fn main() { print(match 1 { true => 1, _ => 2 }) }
EOF
cat >rej-enum-bool-for-int.ache <<'EOF'
enum E { A(int) }
fn main() { let e = E.A(true) print(1) }
EOF
cat >rej-struct-bool-for-int.ache <<'EOF'
struct P { x: int }
fn main() { let p = P(true) print(p.x) }
EOF
cat >rej-match-arm-bool-int.ache <<'EOF'
fn main() { print(match 1 { 1 => true, _ => 2 }) }
EOF
cat >rej-match-arm-int-bool.ache <<'EOF'
fn main() { print(match 1 { 1 => 1, _ => true }) }
EOF
cat >rej-match-wild-struct.ache <<'EOF'
struct P { x: int }
fn main() { print(match P(1) { _ => 1 }) }
EOF
cat >rej-match-wild-map.ache <<'EOF'
fn main() { let m = map_new() print(match m { _ => 1 }) }
EOF
cat >rej-match-wild-array.ache <<'EOF'
fn main() { print(match [1, 2] { _ => 1 }) }
EOF
cat >rej-match-wild-void.ache <<'EOF'
fn f() { print(1) }
fn main() { print(match f() { _ => 1 }) }
EOF
cat >rej-struct-reserved-sort.ache <<'EOF'
struct sort { x: int }
fn main() { print(1) }
EOF
cat >rej-struct-reserved-copy.ache <<'EOF'
struct copy { x: int }
fn main() { print(1) }
EOF
cat >rej-binder-reserved-sort.ache <<'EOF'
enum E { A(int), B }
fn main() { print(match E.A(1) { E.A(sort) => sort, E.B => 0 }) }
EOF
cat >rej-binder-reserved-copy.ache <<'EOF'
enum E { A(int), B }
fn main() { print(match E.A(1) { E.A(copy) => copy, E.B => 0 }) }
EOF
cat >rej-match-int-oob.ache <<'EOF'
fn main() { print(match 1 { 9223372036854775808 => 1, _ => 2 }) }
EOF
cat >rej-match-int-neg-oob.ache <<'EOF'
fn main() { print(match 1 { -9223372036854775809 => 1, _ => 2 }) }
EOF
cat >rej-copy-struct.ache <<'EOF'
struct P { x: int }
fn main() { let p = copy(P(1)) print(p.x) }
EOF
cat >rej-copy-enum.ache <<'EOF'
enum E { A(int) }
fn main() { let e = copy(E.A(1)) print(1) }
EOF
for name in rej-match-bool-int-pattern rej-match-int-bool-pattern \
            rej-enum-bool-for-int rej-struct-bool-for-int \
            rej-match-arm-bool-int rej-match-arm-int-bool \
            rej-match-wild-struct rej-match-wild-map \
            rej-match-wild-array rej-match-wild-void \
            rej-struct-reserved-sort rej-struct-reserved-copy \
            rej-binder-reserved-sort rej-binder-reserved-copy \
            rej-match-int-oob rej-match-int-neg-oob \
            rej-copy-struct rej-copy-enum; do
    enum_reject "$name"
    if "$tmp/seed" check "$name.ache" >/dev/null 2>&1; then
        echo "seed checker accepted merged-kind shape: $name"
        exit 1
    fi
done
echo "PASS native merged-kind rejections"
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
printf 'hello ache\n0\n1\n1\n2\n3\n5\n8\n13\n21\n34\n5050\n6.0\n1\n' \
    | cmp - "$tmp/actual.out"
echo "PASS native fib example"
# Float shapes the checker rejects reject here too, with the
# checker's own diagnostic: rc 1, no output, instead of
# reinterpreting bits.
while IFS='|' read -r name src; do
    printf '%s\n' "$src" >floatbad.ache
    seed_reject floatbad.ache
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
# A bare int literal past the signed 64-bit range rejects like
# the checker, decimal and hex alike; only a unary minus may
# carry the one-past magnitude, as the smallest int.
while IFS='|' read -r name src; do
    printf '%s\n' "$src" >intbad.ache
    seed_reject intbad.ache
done <<'EOF'
integer literal out of range 9223372036854775808|fn main() -> int { print(9223372036854775808) return 0 }
integer literal out of range 99999999999999999999999999|fn main() -> int { print(99999999999999999999999999) return 0 }
integer literal out of range 0x8000000000000000|fn main() -> int { print(0x8000000000000000) return 0 }
integer literal out of range 0xFFFF_FFFF_FFFF_FFFF|fn main() -> int { print(0xFFFF_FFFF_FFFF_FFFF) return 0 }
integer literal out of range 9223372036854775809|fn main() -> int { print(-9223372036854775809) return 0 }
integer literal out of range 92233720368547758080|fn main() -> int { print(-92233720368547758080) return 0 }
integer literal out of range 0x80000000000000000|fn main() -> int { print(-0x80000000000000000) return 0 }
integer literal out of range 92233720368547758080|fn main() -> int { print(match 0 { -92233720368547758080 => 1, _ => 2 }) return 0 }
integer literal out of range 92233720368547758081|fn main() -> int { print(-92233720368547758081) return 0 }
integer literal out of range 9223372036854775808_0|fn main() -> int { print(-9223372036854775808_0) return 0 }
integer literal out of range 0x80000000000000000|fn main() -> int { print(match 0 { -0x80000000000000000 => 1, _ => 2 }) return 0 }
EOF
cat >intmin.ache <<'EOF'
fn main() -> int {
    print(-9223372036854775808)
    print(-0x8000000000000000)
    print(9223372036854775807)
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 intmin.ache intmin.bin
chmod 700 intmin.bin
[[ $(./intmin.bin) == $'-9223372036854775808\n-9223372036854775808\n9223372036854775807' ]]
# A long run of leading zeros is still a small literal, and
# the chunked scan keeps it from costing quadratic time.
printf 'fn main() -> int { print(%s1) print(-%s9223372036854775808) return 0 }\n' \
    "$(printf '0%.0s' $(seq 20000))" "$(printf '0%.0s' $(seq 20000))" >intzeros.ache
timeout 30 env -i PATH=/none ./N3 intzeros.ache intzeros.bin
chmod 700 intzeros.bin
[[ $(./intzeros.bin) == $'1\n-9223372036854775808' ]]
echo "PASS native int literal range"
# String match arms dedupe on decoded bytes through a map, and
# an empty-string arm is a real arm, not a sentinel: two of
# them reject as duplicates.
cat >strdup.ache <<'EOF'
fn main() -> int {
    print(match "" { "" => 1, "a" => 2, "" => 3, _ => 4 })
    return 0
}
EOF
seed_reject strdup.ache
cat >strempty.ache <<'EOF'
fn main() -> int {
    print(match "" { "" => 1, "a" => 2, _ => 3 })
    print(match "a" { "" => 1, "a" => 2, _ => 3 })
    return 0
}
EOF
timeout 30 env -i PATH=/none ./N3 strempty.ache strempty.bin
chmod 700 strempty.bin
[[ $(./strempty.bin) == $'1\n2' ]]
echo "PASS native string match arm dedupe"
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
    seed_reject aliasbad.ache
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
# Legal programs outside the lowered subset: the checker accepts
# them, so the lowerer must refuse by name instead of miscompiling.
while IFS='|' read -r want src; do
    printf '%s\n' "$src" >subset.ache
    "$tmp/seed" check subset.ache >/dev/null
    status=0
    timeout 30 env -i PATH=/none ./N3 subset.ache subset.unsupported \
        >"$tmp/out" 2>"$tmp/err" || status=$?
    [[ $status == 1 && ! -e subset.unsupported && ! -s "$tmp/out" ]]
    printf 'native subset: %s\n' "$want" | cmp - "$tmp/err"
done <<'EOF'
unsupported function pop|fn main() { let mut a = [1] print(pop(a)) }
split outside compiler subset|fn main() { print(len(split("a b", " "))) }
nonempty separator|fn main() { print(join(["a", "b"], "-")) }
more than six parameters|fn f(a: int, b: int, c: int, d: int, e: int, g: int, h: int) -> int { return a } fn main() { print(f(1, 2, 3, 4, 5, 6, 7)) }
function call in global initializer f|fn f() -> int { return 1 } let g = f() fn main() { print(g) }
EOF
echo "PASS native subset rejections"
# Shapes only the checker may judge: a function that cannot fall
# off its end because it loops or exits, an inner binding that
# shadows a local, a global or a function it never calls, and
# nesting as deep as the checker allows.
cat >legal.ache <<'EOF'
let g = 1
fn spin(n: int) -> int {
    let mut i = n
    while true {
        i += 1
        if i > 9 { return i }
    }
}
fn quit() -> int {
    exit(4)
}
fn unused() -> int { return 1 }
fn main() -> int {
    let x = 1
    if true {
        let x = "inner"
        let g = 2.5
        let unused = true
        print(x)
        print(g)
        print(unused)
    }
    print(x + g)
    print(spin(0))
    return quit()
}
EOF
run_probe legal 4
awk 'BEGIN {
    printf "fn main() {\n"
    for (i = 0; i < 250; i++) printf "if true {"
    printf "print(1"
    for (i = 0; i < 400; i++) printf " + 1"
    printf ")"
    for (i = 0; i < 250; i++) printf "}"
    printf "\n}\n"
}' >deep.ache
run_probe deep
echo "PASS native legal shapes the checker accepts"
# Runtime traps carry the C backend's text and exit status.
traps=0
while IFS='|' read -r want src; do
    printf '%s\n' "$src" >trap.ache
    rm -f trap.bin
    run_probe trap "$want"
    [[ -s "$tmp/actual.err" ]]
    traps=$((traps + 1))
done <<'EOF'
1|fn main() { let z = 0 print(1) print(1 / z) }
1|fn main() { let z = 0 print(1 % z) }
1|fn main() { let m = -9223372036854775807 - 1 let d = -1 print(m / d) }
1|fn main() { let n = 64 print(1 << n) }
1|fn main() { let n = -1 print(1 >> n) }
1|fn main() { print(byte_at("abc", 3)) }
1|fn main() { print(byte_at("abc", -1)) }
1|fn main() { print(slice("abc", 2, 1)) }
1|fn main() { print(slice("abc", 0, 4)) }
1|fn main() { print(chr(0)) }
1|fn main() { print(chr(256)) }
1|fn main() { let a = [1, 2] print(a[2]) }
1|fn main() { let a = ["x"] print(a[-9223372036854775807 - 1]) }
1|fn main() { let mut a = [1, 2] a[5] = 1 }
1|fn main() { let mut a = [1, 2] a[5] += 1 }
1|fn main() { print(abs(-9223372036854775807 - 1)) }
1|fn main() { print(arg(1)) }
1|fn main() { print(write_bytes("trap.out", [1, 256])) }
2|fn main() { print(read_file("no-such-file")) }
2|fn main() { print(read_file(".")) }
1|fn f(n: int) -> int { let s = str(f(n + 1)) return len(s) } fn main() { print(f(0)) }
EOF
[[ ! -e trap.out && $traps == 21 ]]
# A trap naming a path or key escapes control bytes, as in the
# C backend, instead of handing raw ESC/BEL/DEL to the terminal.
printf 'fn main() { let m = map_new() print(map_get(m, "A\033]52;c;aGVsbG8=\007B\177C")) }\n' >ctrlkey.ache
run_probe ctrlkey 1
printf 'fn main() { print(read_file("no\033[31msuch")) }\n' >ctrlpath.ache
run_probe ctrlpath 2
# Address space is capped so that the doubling fails early.
cat >oom.ache <<'EOF'
fn main() {
    let mut s = "0123456789abcdef"
    while true { s += s }
}
EOF
(ulimit -v 200000; run_probe oom 1; [[ -s "$tmp/actual.err" ]])
# A source or output the native compiler cannot use is named too.
status=0
timeout 30 env -i PATH=/none ./N3 no-such.ache none.bin 2>"$tmp/err" || status=$?
[[ $status == 2 ]]
printf 'cannot open no-such.ache\n' | cmp - "$tmp/err"
status=0
timeout 30 env -i PATH=/none ./N3 legal.ache legal.bin 2>"$tmp/err" || status=$?
[[ $status == 2 ]]
printf 'error: output already exists: legal.bin\n' | cmp - "$tmp/err"
head -c 2097153 /dev/zero | tr '\0' ' ' >big.ache
status=0
timeout 30 env -i PATH=/none ./N3 big.ache big.bin 2>"$tmp/err" || status=$?
[[ $status == 1 && ! -e big.bin ]]
printf 'native runtime: over 2 MiB: big.ache\n' | cmp - "$tmp/err"
echo "PASS native runtime traps match C reference"
# join sizes its result once: a prefix copied per part would need
# gigabytes here. The strings also outnumber the slots of the
# length cache, so a stale entry would show.
cat >joinlen.ache <<'EOF'
fn main() {
    let mut parts = split("", ",")
    print(len(join(parts, "")))
    let mut unit = ""
    for i in 0..20000 {
        if i % 97 == 0 { unit = "" }
        unit += chr(97 + i % 26)
        push(parts, unit)
    }
    let all = join(parts, "")
    print(len(all))
    let mut sum = 0
    for p in parts { sum += len(p) + byte_at(p, len(p) - 1) }
    for p in parts { sum += len(p) * 3 }
    print(sum)
    print(slice(all, 0, 200))
    print(slice(all, len(all) - 200, len(all)))
}
EOF
(ulimit -v 2000000; run_probe joinlen)
echo "PASS native join and length cache"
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
# The checker reads number literals bytewise: 200000 digits each.
awk 'BEGIN {
    for (i = 0; i < 200000; i++) z = z "0"
    printf "fn main() {\n    print(%s7)\n    print(0x%s7)\n    print(1.%s5)\n}\n", z, z, z
}' >longnum.ache
compile_budget longnum.ache longnum.bin 3
timeout 30 env -i PATH=/none ./longnum.bin >"$tmp/actual.out"
printf '7\n7\n1.0\n' | cmp - "$tmp/actual.out"
echo "PASS native long-number compile is not quadratic"
echo "ALL NATIVE TESTS PASS"
