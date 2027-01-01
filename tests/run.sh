#!/bin/bash
# pipefail: a crashing producer must not hide behind a succeeding diff.
set -eo pipefail
# A hang is a failure, not a slow pass. timeout is GNU coreutils;
# where it is absent (stock macOS) the checks simply run unwrapped.
TO=""
command -v timeout > /dev/null 2>&1 && TO="timeout 30"
# Every scratch file lives in one private per-run directory. Fixed
# ache-* names directly under /tmp let a pre-planted symlink redirect a write onto
# its target, and let two concurrent runs clobber each other's
# fixtures and binaries. mktemp -d creates the directory mode 700
# under an unpredictable name; the trap removes it on success and
# keeps it (printing the path) on failure, so the failing fixture
# survives for inspection. TMPD is exported for the python3 pty test.
TMPD=$(mktemp -d "${TMPDIR:-/tmp}/ache-tests.XXXXXXXX") || { echo "FAIL mktemp -d"; exit 1; }
export TMPD
trap 'rc=$?; if [ $rc -eq 0 ]; then rm -rf "$TMPD"; else echo "scratch kept in $TMPD" >&2; fi' EXIT
# uname failure must not silently skip the Linux-only checks below.
OS=$(uname -s) || { echo "FAIL uname -s"; exit 1; }
ARCH=$(uname -m) || { echo "FAIL uname -m"; exit 1; }
# A negative test passes only on the exact expected exit code:
# 1 is a source/module error or a runtime trap, 2 is usage/IO.
# Anything else -- a crash (128+signal), timeout's 124, a missing
# binary's 127 -- is a failure, not a rejection. Callers keep their
# own redirections; they apply to the command run here.
expect_fail() {
    want=$1; label=$2; shift 2
    rc=0; $TO "$@" || rc=$?
    if [ $rc -ne "$want" ]; then echo "FAIL $label (rc=$rc, want $want)"; exit 1; fi
}
cc -O2 -Wall -Wextra -Werror -o seed/ache seed/ache.c
# Sync guard: the builtin name set is written three times (seed
# is_builtin_name, is_reserved in check.ache and emit.ache). Adding a
# builtin to fewer than all three must fail here, not drift silently.
# (Prelude byte-identity is already locked by emit_diff below.)
awk '/static int is_builtin_name/,/^}/' seed/ache.c | grep -o '"[a-z_][a-z_0-9]*"' | tr -d '"' | sort > $TMPD/ache-names-seed.txt
awk '/fn is_reserved/,/^}/' compiler/check.ache | grep -o '"[a-z_][a-z_0-9]*"' | tr -d '"' | sort > $TMPD/ache-names-check.txt
awk '/fn is_reserved/,/^}/' compiler/emit.ache | grep -o '"[a-z_][a-z_0-9]*"' | tr -d '"' | sort > $TMPD/ache-names-emit.txt
diff $TMPD/ache-names-seed.txt $TMPD/ache-names-check.txt || { echo "FAIL builtin names drift: seed vs check.ache"; exit 1; }
diff $TMPD/ache-names-seed.txt $TMPD/ache-names-emit.txt || { echo "FAIL builtin names drift: seed vs emit.ache"; exit 1; }
out=$(uniq -d $TMPD/ache-names-seed.txt) || { echo "FAIL duplicate builtin name (rc=$?)"; exit 1; }
[ -z "$out" ] || { echo "FAIL duplicate builtin name"; exit 1; }
# Same drift guard for the global-initializer walk depth limit, which
# is also written three times (seed, check.ache, emit.ache): a long
# call chain from a global initializer must hit the same limit in all
# three, or emit rejects programs check accepts.
for f in seed/ache.c compiler/check.ache compiler/emit.ache; do
    grep -Eo 'init_depth > [0-9]+' "$f"
done > $TMPD/ache-init-depth.txt
out=$(sort -u $TMPD/ache-init-depth.txt | wc -l) || { echo "FAIL init_depth limit drift (rc=$?)"; exit 1; }
lines=$(wc -l < $TMPD/ache-init-depth.txt) || { echo "FAIL init_depth limit drift (rc=$?)"; exit 1; }
[ "$out" -eq 1 ] && [ "$lines" -eq 3 ] || { echo "FAIL init_depth limit drift"; cat $TMPD/ache-init-depth.txt; exit 1; }
# examples/vision/hello.ache is a lex/parse fixture only:
# check rejects it, and it must stay out of the runnable
# examples set. examples/hello.ache actually runs and is
# asserted below with the other runnable examples.
./seed/ache lex examples/vision/hello.ache | diff - tests/vision-hello.tokens
# the product lexer reads by looping: a pipe has no seekable
# size (ftell -1 used to become malloc(0) + SIZE_MAX fread), a
# directory is a read error, and a NUL byte is rejected
rm -f $TMPD/ache-lexfifo; mkfifo $TMPD/ache-lexfifo
printf 'fn main() { print(1) }\n' > $TMPD/ache-lexfifo &
./seed/ache lex $TMPD/ache-lexfifo > $TMPD/ache-lex-pipe.tokens
grep -q '^EOF ' $TMPD/ache-lex-pipe.tokens || { echo "FAIL ache lex pipe"; exit 1; }
rc=0; ./seed/ache lex examples > /dev/null 2>&1 || rc=$?
[ $rc -eq 2 ] || { echo "FAIL ache lex directory rc=$rc"; exit 1; }
printf 'fn main() {}\0garbage\n' > $TMPD/ache-lexnul.ache
rc=0; ./seed/ache lex $TMPD/ache-lexnul.ache > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL ache lex NUL rc=$rc"; exit 1; }
./seed/ache parse examples/vision/hello.ache | diff - tests/vision-hello.ast
expect_fail 1 "fixture hello accepted as runnable" ./seed/ache check examples/vision/hello.ache 2>/dev/null
./seed/ache parse examples/types.ache | diff - tests/types.ast
./seed/ache parse examples/match.ache | diff - tests/match.ast
printf 'let x = "unterminated\n' > $TMPD/ache-bad.ache
expect_fail 1 "bad string" ./seed/ache lex $TMPD/ache-bad.ache 2>/dev/null
printf 'fn main( { }\n' > $TMPD/ache-bad3.ache
expect_fail 1 "bad syntax" ./seed/ache parse $TMPD/ache-bad3.ache 2>/dev/null
./seed/ache emit-c examples/hello.ache > $TMPD/ache-hello-ex.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-hello-ex $TMPD/ache-hello-ex.c
$TMPD/ache-hello-ex | diff - tests/hello.expected
./seed/ache emit-c examples/fib.ache > $TMPD/ache-fib.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-fib $TMPD/ache-fib.c
$TMPD/ache-fib | diff - tests/fib.expected
./seed/ache emit-c examples/arrays.ache > $TMPD/ache-arrays.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-arrays $TMPD/ache-arrays.c
$TMPD/ache-arrays | diff - tests/arrays.expected
./seed/ache emit-c examples/structs.ache > $TMPD/ache-structs.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-structs $TMPD/ache-structs.c
$TMPD/ache-structs | diff - tests/structs.expected
./seed/ache emit-c examples/io.ache > $TMPD/ache-io.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-io $TMPD/ache-io.c
$TMPD/ache-io 2>/dev/null | diff - tests/io.expected
./seed/ache emit-c examples/maps.ache > $TMPD/ache-maps.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-maps $TMPD/ache-maps.c
$TMPD/ache-maps | diff - tests/maps.expected
./seed/ache emit-c examples/globals.ache > $TMPD/ache-globals.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-globals $TMPD/ache-globals.c
$TMPD/ache-globals | diff - tests/globals.expected
./seed/ache emit-c examples/strings.ache > $TMPD/ache-strings.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-strings $TMPD/ache-strings.c
$TMPD/ache-strings | diff - tests/strings.expected
./seed/ache emit-c examples/enums.ache > $TMPD/ache-enums.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-enums $TMPD/ache-enums.c
$TMPD/ache-enums | diff - tests/enums.expected
./seed/ache emit-c examples/match.ache > $TMPD/ache-match.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-match $TMPD/ache-match.c
$TMPD/ache-match | diff - tests/match.expected
./seed/ache emit-c examples/types.ache > $TMPD/ache-types.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-types $TMPD/ache-types.c
$TMPD/ache-types | diff - tests/types.expected
./seed/ache pack examples/fib.ache $TMPD/ache-fib.acheb > /dev/null
./seed/ache info $TMPD/ache-fib.acheb > /dev/null
./seed/ache dump $TMPD/ache-fib.acheb > $TMPD/ache-dump.txt
./seed/ache parse examples/fib.ache | diff - $TMPD/ache-dump.txt
cp $TMPD/ache-fib.acheb $TMPD/ache-renamed.txt
./seed/ache info $TMPD/ache-renamed.txt > /dev/null
cp examples/fib.ache $TMPD/ache-fake.acheb
expect_fail 1 "text accepted as module" ./seed/ache info $TMPD/ache-fake.acheb 2>/dev/null
# the meta hash is standard FNV-1a 64, so outside tools can verify it:
# fnv1a64("fn main() { print(1) }\n") = 04b8b83fb22573fe
printf 'fn main() { print(1) }\n' > $TMPD/ache-fnv.ache
./seed/ache pack $TMPD/ache-fnv.ache $TMPD/ache-fnv.acheb > /dev/null
./seed/ache info $TMPD/ache-fnv.acheb | grep -q "source fnv1a64: 04b8b83fb22573fe" || { echo "FAIL meta hash is not standard FNV-1a"; exit 1; }
./seed/ache info $TMPD/ache-fnv.acheb | grep -q "^  module version: 5$" || { echo "FAIL info module version"; exit 1; }
# a string table past one arena chunk: loading must not move earlier
# allocations out from under the pointers already handed out
{ printf 'fn main() { let a = "'; head -c 70000 /dev/zero | tr '\0' x; printf '"; let b = "tail"; print(len(a) + len(b)) }\n'; } > $TMPD/ache-bigstr.ache
./seed/ache pack $TMPD/ache-bigstr.ache $TMPD/ache-bigstr.acheb > /dev/null
./seed/ache info $TMPD/ache-bigstr.acheb > /dev/null
./seed/ache dump $TMPD/ache-bigstr.acheb > $TMPD/ache-bigstr.dump
./seed/ache parse $TMPD/ache-bigstr.ache | diff - $TMPD/ache-bigstr.dump
# corrupt modules fail cleanly with exit 1, never crash: section
# lengths that wrap past 2^64, a section count aliasing through
# 32 bits, and a varint with bits beyond 64
printf '\211\101\103\110\105\015\012\032\004\000\002\001\340\377\377\377\377\377\377\377\377\001\000\000\000\000\003\040\000\000\000\000' > $TMPD/ache-wrap.acheb
rc=0; ./seed/ache info $TMPD/ache-wrap.acheb 2>/dev/null || rc=$?
[ $rc -eq 1 ] || { echo "FAIL wrap section info rc=$rc"; exit 1; }
rc=0; ./seed/ache dump $TMPD/ache-wrap.acheb 2>/dev/null || rc=$?
[ $rc -eq 1 ] || { echo "FAIL wrap section dump rc=$rc"; exit 1; }
printf '\211\101\103\110\105\015\012\032\004\000\201\200\200\200\020\000' > $TMPD/ache-nsecalias.acheb
rc=0; ./seed/ache info $TMPD/ache-nsecalias.acheb 2>/dev/null || rc=$?
[ $rc -eq 1 ] || { echo "FAIL nsec alias rc=$rc"; exit 1; }
printf '\211\101\103\110\105\015\012\032\004\000\001\001\377\377\377\377\377\377\377\377\377\177\000\000\000\000' > $TMPD/ache-varintovf.acheb
rc=0; ./seed/ache info $TMPD/ache-varintovf.acheb 2>/dev/null || rc=$?
[ $rc -eq 1 ] || { echo "FAIL varint overflow rc=$rc"; exit 1; }
# canonical form + diagnostics: a flipped section type byte (not
# CRC-covered) and a CRC mismatch both fail with exit 1, empty
# stdout, and a stderr diagnostic, for info exactly as for dump
cp $TMPD/ache-fib.acheb $TMPD/ache-typeflip.acheb
printf '\003' | dd of=$TMPD/ache-typeflip.acheb bs=1 seek=11 conv=notrunc 2>/dev/null
cp $TMPD/ache-fib.acheb $TMPD/ache-crcflip.acheb
size=$(wc -c < $TMPD/ache-crcflip.acheb) || { echo "FAIL crcflip size (rc=$?)"; exit 1; }
printf '\377' | dd of=$TMPD/ache-crcflip.acheb bs=1 seek=$((size - 1)) conv=notrunc 2>/dev/null
for f in $TMPD/ache-typeflip.acheb $TMPD/ache-crcflip.acheb; do
    for cmd in info dump; do
        rc=0; ./seed/ache $cmd $f > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
        [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && [ -s $TMPD/ache-corrupt.err ] || { echo "FAIL corrupt module $cmd $f rc=$rc"; exit 1; }
    done
done
# CRC-correct but semantically corrupt modules: a bad AST node
# kind (250) and a meta node count (999) that disagrees with the
# tree (1 node) must fail for info exactly as for dump, with the
# specific diagnostic (not a CRC error). Tiny hand-built modules:
# strings=[00], one AST node, meta=hash0+count, CRCs precomputed
# into the section table.
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\006\334\233\313\005\003\011\070\044\016\221\000\372\000\000\000\000\000\000\000\000\000\000\000\000\000\001' > $TMPD/ache-badkind.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\006\361\254\274\010\003\012\376\230\321\154\000\000\000\001\001\000\000\000\000\000\000\000\000\000\000\347\007' > $TMPD/ache-badcount.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd $TMPD/ache-badkind.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "bad node kind 250" $TMPD/ache-corrupt.err || { echo "FAIL bad node kind $cmd rc=$rc"; exit 1; }
    rc=0; ./seed/ache $cmd $TMPD/ache-badcount.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "node count mismatch" $TMPD/ache-corrupt.err || { echo "FAIL node count $cmd rc=$rc"; exit 1; }
done
# the string table is validated before it is copied: pack interns
# node text, so entries are non-empty and unique, and a count the
# section is too short to hold is corrupt however good the CRCs are
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\200\002\345\156\001\006\260\235\247\021\003\011\070\044\016\221\002\001\141\001\141\000\000\001\001\001\000\000\000\000\000\000\000\000\000\001' > $TMPD/ache-dupstr.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\201\052\074\140\001\006\163\316\212\072\003\011\070\044\016\221\002\000\002\141\142\000\000\001\001\002\000\000\000\000\000\000\000\000\000\001' > $TMPD/ache-emptystr.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\003\014\136\151\151\001\006\361\254\274\010\003\011\070\044\016\221\300\204\075\000\000\001\001\000\000\000\000\000\000\000\000\000\000\001' > $TMPD/ache-shortstrs.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd $TMPD/ache-dupstr.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "duplicate string" $TMPD/ache-corrupt.err || { echo "FAIL duplicate string $cmd rc=$rc"; exit 1; }
    rc=0; ./seed/ache $cmd $TMPD/ache-emptystr.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "empty string" $TMPD/ache-corrupt.err || { echo "FAIL empty string $cmd rc=$rc"; exit 1; }
    rc=0; ./seed/ache $cmd $TMPD/ache-shortstrs.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "too short for its count" $TMPD/ache-corrupt.err || { echo "FAIL short string table $cmd rc=$rc"; exit 1; }
done
# node fields are range-checked, not truncated into the int
# fields they are read back into: the root is a program, the
# flag is a mut bit set only on a let, positions are 1-based
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\006\124\177\340\303\003\011\070\044\016\221\000\001\000\001\001\000\000\000\000\000\000\000\000\000\000\001' > $TMPD/ache-rootkind.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\012\031\211\334\231\003\011\070\044\016\221\000\000\200\200\200\200\020\001\001\000\000\000\000\000\000\000\000\000\000\001' > $TMPD/ache-bigflag.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\006\101\205\334\065\003\011\070\044\016\221\000\000\001\001\001\000\000\000\000\000\000\000\000\000\000\001' > $TMPD/ache-letflag.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\006\243\241\302\261\003\011\070\044\016\221\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\001' > $TMPD/ache-zeroline.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\012\274\236\052\306\003\011\070\044\016\221\000\000\000\200\200\200\200\020\001\000\000\000\000\000\000\000\000\000\000\001' > $TMPD/ache-bigline.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd $TMPD/ache-rootkind.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "root node is not a program" $TMPD/ache-corrupt.err || { echo "FAIL rootkind $cmd rc=$rc"; exit 1; }
    rc=0; ./seed/ache $cmd $TMPD/ache-bigflag.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "bad node flag" $TMPD/ache-corrupt.err || { echo "FAIL bigflag $cmd rc=$rc"; exit 1; }
    rc=0; ./seed/ache $cmd $TMPD/ache-letflag.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "bad node flag" $TMPD/ache-corrupt.err || { echo "FAIL letflag $cmd rc=$rc"; exit 1; }
    rc=0; ./seed/ache $cmd $TMPD/ache-zeroline.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "node position out of range" $TMPD/ache-corrupt.err || { echo "FAIL zeroline $cmd rc=$rc"; exit 1; }
    rc=0; ./seed/ache $cmd $TMPD/ache-bigline.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "node position out of range" $TMPD/ache-corrupt.err || { echo "FAIL bigline $cmd rc=$rc"; exit 1; }
done
# string ids appear in first-appearance order and every table
# entry is referenced: pack collects the table from the tree,
# so a jump ahead or a leftover entry is not its output
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\072\123\354\367\001\006\163\316\212\072\003\011\070\044\016\221\002\001\141\001\142\000\000\001\001\002\000\000\000\000\000\000\000\000\000\001' > $TMPD/ache-strorder.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\072\123\354\367\001\022\165\300\242\111\003\011\024\105\000\177\002\001\141\001\142\000\000\001\001\000\001\005\000\001\001\001\001\022\000\001\001\001\000\000\000\000\000\000\000\000\000\003' > $TMPD/ache-unrefstr.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd $TMPD/ache-strorder.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "out of first-appearance order" $TMPD/ache-corrupt.err || { echo "FAIL strorder $cmd rc=$rc"; exit 1; }
    rc=0; ./seed/ache $cmd $TMPD/ache-unrefstr.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "unreferenced string" $TMPD/ache-corrupt.err || { echo "FAIL unrefstr $cmd rc=$rc"; exit 1; }
done
# text presence is fixed by node kind: a program root carrying
# text and an ident without any are not trees pack could write
printf '\211\101\103\110\105\015\012\032\005\000\003\002\003\152\173\106\271\001\006\260\235\247\021\003\011\070\044\016\221\001\001\170\000\000\001\001\001\000\000\000\000\000\000\000\000\000\001' > $TMPD/ache-roottext.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\014\144\034\173\322\003\011\202\165\007\010\000\000\000\001\001\000\001\022\000\001\001\000\000\000\000\000\000\000\000\000\000\002' > $TMPD/ache-notext.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd $TMPD/ache-roottext.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "bad node text (program)" $TMPD/ache-corrupt.err || { echo "FAIL roottext $cmd rc=$rc"; exit 1; }
    rc=0; ./seed/ache $cmd $TMPD/ache-notext.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "bad node text (ident)" $TMPD/ache-corrupt.err || { echo "FAIL notext $cmd rc=$rc"; exit 1; }
done
# fixed-text kinds carry only the spellings the parser produces:
# a bool reading "yes", a nil or try with other text, and bin/un
# operators outside the grammar are not pack output
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\370\235\121\143\001\014\063\157\361\120\003\011\202\165\007\010\001\003\171\145\163\000\000\001\001\000\001\026\000\001\001\001\000\000\000\000\000\000\000\000\000\002' > $TMPD/ache-boolyes.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\003\152\173\106\271\001\014\226\274\255\233\003\011\202\165\007\010\001\001\170\000\000\001\001\000\001\027\000\001\001\001\000\000\000\000\000\000\000\000\000\002' > $TMPD/ache-nilx.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\003\152\173\106\271\001\014\056\214\250\206\003\011\202\165\007\010\001\001\170\000\000\001\001\000\001\020\000\001\001\001\000\000\000\000\000\000\000\000\000\002' > $TMPD/ache-tryx.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\004\202\142\331\034\001\014\305\357\164\277\003\011\202\165\007\010\001\002\100\100\000\000\001\001\000\001\016\000\001\001\001\000\000\000\000\000\000\000\000\000\002' > $TMPD/ache-binop.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\003\364\303\104\221\001\014\140\074\050\164\003\011\202\165\007\010\001\001\100\000\000\001\001\000\001\017\000\001\001\001\000\000\000\000\000\000\000\000\000\002' > $TMPD/ache-unop.acheb
for spec in "boolyes bool" "nilx nil" "tryx try" "binop bin" "unop un"; do
    set -- $spec
    for cmd in info dump; do
        rc=0; ./seed/ache $cmd $TMPD/ache-$1.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
        [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "bad node text ($2)" $TMPD/ache-corrupt.err || { echo "FAIL $1 $cmd rc=$rc"; exit 1; }
    done
done
# no string table entry contains a NUL byte: the lexer rejects
# NUL anywhere in source, so pack never interns one
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\040\320\136\003\001\014\235\035\145\326\003\011\202\165\007\010\001\003\141\000\142\000\000\001\001\000\001\025\000\001\001\001\000\000\000\000\000\000\000\000\000\002' > $TMPD/ache-nulstr.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd $TMPD/ache-nulstr.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "NUL byte in string table" $TMPD/ache-corrupt.err || { echo "FAIL nulstr $cmd rc=$rc"; exit 1; }
done
# only the root is a program node: a nested program child is not
# a tree pack could write
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\014\364\277\145\234\003\011\202\165\007\010\000\000\000\001\001\000\001\000\000\001\001\000\000\000\000\000\000\000\000\000\000\002' > $TMPD/ache-nestedprog.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd $TMPD/ache-nestedprog.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "nested program node" $TMPD/ache-corrupt.err || { echo "FAIL nestedprog $cmd rc=$rc"; exit 1; }
done
# child count and child kinds are fixed by the grammar: a bin
# with no operands, a fn with no body, a let with two
# initializers, a block at program level, a use of a literal,
# and a leaf carrying a child are not trees pack could write
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\361\062\033\353\001\022\126\121\233\026\003\011\024\105\000\177\002\001\170\001\053\000\000\001\001\000\001\005\000\001\001\001\001\016\000\001\001\002\000\000\000\000\000\000\000\000\000\003' > $TMPD/ache-binshape.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\006\276\306\162\021\001\014\276\057\266\310\003\011\202\165\007\010\001\004\155\141\151\156\000\000\001\001\000\001\002\000\001\001\001\000\000\000\000\000\000\000\000\000\002' > $TMPD/ache-fnshape.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\007\113\065\243\342\001\030\055\273\340\044\003\011\267\320\144\341\003\001\170\001\061\001\062\000\000\001\001\000\001\005\000\001\001\001\002\023\000\001\001\002\000\023\000\001\001\003\000\000\000\000\000\000\000\000\000\004' > $TMPD/ache-letshape.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\014\342\375\364\007\003\011\202\165\007\010\000\000\000\001\001\000\001\004\000\001\001\000\000\000\000\000\000\000\000\000\000\002' > $TMPD/ache-progshape.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\003\136\202\106\266\001\022\061\050\122\115\003\011\024\105\000\177\001\001\061\000\000\001\001\000\001\001\000\001\001\000\001\023\000\001\001\001\000\000\000\000\000\000\000\000\000\003' > $TMPD/ache-useshape.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\007\123\255\255\003\001\030\362\017\001\364\003\011\267\320\144\341\003\001\170\001\061\001\171\000\000\001\001\000\001\005\000\001\001\001\001\023\000\001\001\002\001\022\000\001\001\003\000\000\000\000\000\000\000\000\000\004' > $TMPD/ache-intshape.acheb
for spec in "binshape bin" "fnshape fn" "letshape let" "progshape program" "useshape use" "intshape int"; do
    set -- $spec
    for cmd in info dump; do
        rc=0; ./seed/ache $cmd $TMPD/ache-$1.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
        [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "bad node shape ($2)" $TMPD/ache-corrupt.err || { echo "FAIL $1 $cmd rc=$rc"; exit 1; }
    done
done
# name texts are identifiers the lexer could have produced,
# never keywords; the param reading "->" is only the fn
# return-type marker, just before the body, carrying its type:
# a fn named "ab d" or "else", a struct field named "->", an
# early "->" param, and a "->" with no type are not pack output
printf '\211\101\103\110\105\015\012\032\005\000\003\002\006\015\332\214\230\001\022\075\371\256\361\003\011\024\105\000\177\001\004\141\142\040\144\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\000\000\000\000\000\000\000\000\000\003' > $TMPD/ache-badname.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\006\121\136\341\373\001\022\075\371\256\361\003\011\024\105\000\177\001\004\145\154\163\145\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\000\000\000\000\000\000\000\000\000\003' > $TMPD/ache-kwname.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\012\170\236\166\017\001\030\034\307\103\312\003\011\267\320\144\341\003\001\123\002\055\076\003\151\156\164\000\000\001\001\000\001\031\000\001\001\001\001\003\000\001\001\002\001\022\000\001\001\003\000\000\000\000\000\000\000\000\000\004' > $TMPD/ache-arrowstruct.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\017\311\201\067\063\001\044\341\247\356\027\003\011\233\261\152\017\004\004\155\141\151\156\002\055\076\003\151\156\164\001\170\000\000\001\001\000\001\002\000\001\001\001\003\003\000\001\001\002\001\022\000\001\001\003\000\003\000\001\001\004\000\004\000\001\001\000\000\000\000\000\000\000\000\000\000\006' > $TMPD/ache-arrowearly.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\011\056\305\150\310\001\030\125\075\050\374\003\011\267\320\144\341\002\004\155\141\151\156\002\055\076\000\000\001\001\000\001\002\000\001\001\001\002\003\000\001\001\002\000\004\000\001\001\000\000\000\000\000\000\000\000\000\000\004' > $TMPD/ache-arrownotype.acheb
for spec in "badname bad node text (fn)" "kwname bad node text (fn)" "arrowstruct bad node shape (struct)" "arrowearly bad node shape (fn)" "arrownotype bad node shape (fn)"; do
    set -- $spec; name=$1; shift
    for cmd in info dump; do
        rc=0; ./seed/ache $cmd $TMPD/ache-$name.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
        [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -qF "$*" $TMPD/ache-corrupt.err || { echo "FAIL $name $cmd rc=$rc"; exit 1; }
    done
done
# literal texts are the lexer's token spellings: an int reading
# "abc" or "0x_" (no hex digit), a float reading "1" or "1e+",
# and a string without quotes or ending in an escaped quote are
# not pack output; real hex/underscore/float/escape spellings are
printf '\211\101\103\110\105\015\012\032\005\000\003\002\012\374\273\225\015\001\036\037\037\244\122\003\011\041\340\143\226\002\004\155\141\151\156\003\141\142\143\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\023\000\001\001\002\000\000\000\000\000\000\000\000\000\005' > $TMPD/ache-intabc.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\012\047\171\251\377\001\036\037\037\244\122\003\011\041\340\143\226\002\004\155\141\151\156\003\060\170\137\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\023\000\001\001\002\000\000\000\000\000\000\000\000\000\005' > $TMPD/ache-inthexempty.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\010\246\321\322\217\001\036\247\057\241\117\003\011\041\340\143\226\002\004\155\141\151\156\001\061\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\024\000\001\001\002\000\000\000\000\000\000\000\000\000\005' > $TMPD/ache-floatint.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\012\051\312\157\126\001\036\247\057\241\117\003\011\041\340\143\226\002\004\155\141\151\156\003\061\145\053\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\024\000\001\001\002\000\000\000\000\000\000\000\000\000\005' > $TMPD/ache-floatexpempty.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\017\257\076\126\153\001\036\002\374\375\204\003\011\041\340\143\226\002\004\155\141\151\156\010\156\157\161\165\157\164\145\163\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\025\000\001\001\002\000\000\000\000\000\000\000\000\000\005' > $TMPD/ache-strnoq.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\012\036\342\127\077\001\036\002\374\375\204\003\011\041\340\143\226\002\004\155\141\151\156\003\042\134\042\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\025\000\001\001\002\000\000\000\000\000\000\000\000\000\005' > $TMPD/ache-strunterm.acheb
for spec in "intabc int" "inthexempty int" "floatint float" "floatexpempty float" "strnoq string" "strunterm string"; do
    set -- $spec
    for cmd in info dump; do
        rc=0; ./seed/ache $cmd $TMPD/ache-$1.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
        [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "bad node text ($2)" $TMPD/ache-corrupt.err || { echo "FAIL $1 $cmd rc=$rc"; exit 1; }
    done
done
# literal values fit the checker's range too: an int past
# INT64_MAX (bare 2^63 included; only a unary minus may carry
# that magnitude), a hex int past it, and floats overflowing
# to inf or underflowing a nonzero literal to zero are not
# pack output either
printf '\211\101\103\110\105\015\012\032\005\000\003\002\040\205\255\012\253\001\052\246\100\132\273\003\011\326\010\152\023\003\004\155\141\151\156\005\160\162\151\156\164\023\071\071\071\071\071\071\071\071\071\071\071\071\071\071\071\071\071\071\071\000\000\001\001\000\001\002\000\001\010\001\001\004\000\001\015\000\001\012\000\001\015\000\001\013\000\001\023\000\002\022\000\001\022\002\000\023\000\001\046\003\000\325\227\256\002\110\077\031\265\007' > $TMPD/ache-intbig.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\040\375\077\134\233\001\052\246\100\132\273\003\011\326\010\152\023\003\004\155\141\151\156\005\160\162\151\156\164\023\071\062\062\063\063\067\062\060\063\066\070\065\064\067\067\065\070\060\070\000\000\001\001\000\001\002\000\001\010\001\001\004\000\001\015\000\001\012\000\001\015\000\001\013\000\001\023\000\002\022\000\001\022\002\000\023\000\001\046\003\000\325\227\256\002\110\077\031\265\007' > $TMPD/ache-intminbare.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\037\232\321\030\216\001\052\377\376\034\271\003\011\357\155\046\035\003\004\155\141\151\156\005\160\162\151\156\164\022\060\170\146\146\146\146\146\146\146\146\146\146\146\146\146\146\146\146\000\000\001\001\000\001\002\000\001\010\001\001\004\000\001\015\000\001\012\000\001\015\000\001\013\000\001\023\000\002\022\000\001\022\002\000\023\000\001\045\003\000\026\311\343\373\125\200\261\164\007' > $TMPD/ache-hexbig.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\024\004\365\126\343\001\052\352\154\056\213\003\011\214\211\231\274\003\004\155\141\151\156\005\160\162\151\156\164\007\071\056\065\145\063\060\070\000\000\001\001\000\001\002\000\001\010\001\001\004\000\001\015\000\001\012\000\001\015\000\001\013\000\001\023\000\002\022\000\001\022\002\000\024\000\001\032\003\000\373\264\247\060\377\301\154\076\007' > $TMPD/ache-floatinf.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\025\057\276\111\132\001\052\335\006\354\212\003\011\135\204\247\041\003\004\155\141\151\156\005\160\162\151\156\164\010\061\056\065\145\055\063\071\070\000\000\001\001\000\001\002\000\001\010\001\001\004\000\001\015\000\001\012\000\001\015\000\001\013\000\001\023\000\002\022\000\001\022\002\000\024\000\001\033\003\000\112\375\327\327\210\074\073\163\007' > $TMPD/ache-floatzero.acheb
for spec in "intbig int" "intminbare int" "hexbig int" "floatinf float" "floatzero float"; do
    set -- $spec
    for cmd in info dump; do
        rc=0; ./seed/ache $cmd $TMPD/ache-$1.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
        [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "bad node text ($2)" $TMPD/ache-corrupt.err || { echo "FAIL $1 $cmd rc=$rc"; exit 1; }
    done
done
printf 'fn main() { print(-9223372036854775808) }\n' > $TMPD/ache-intmin.ache
./seed/ache pack $TMPD/ache-intmin.ache $TMPD/ache-intmin.acheb > /dev/null
./seed/ache info $TMPD/ache-intmin.acheb > /dev/null
printf 'fn main() { print(0x1F + 1_000) print(1.5e3) print("a\\nb") }\n' > $TMPD/ache-lits.ache
./seed/ache pack $TMPD/ache-lits.ache $TMPD/ache-lits.acheb > /dev/null
./seed/ache info $TMPD/ache-lits.acheb > /dev/null
# a struct field always carries its type ident (enum variants
# and fn params may have none): a field param with no type
# child is not a tree pack could write
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\276\233\141\055\001\022\365\342\027\243\003\011\024\105\000\177\002\001\123\001\170\000\000\001\001\000\001\031\000\001\001\001\001\003\000\001\001\002\000\000\000\000\000\000\000\000\000\003' > $TMPD/ache-structnotype.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd $TMPD/ache-structnotype.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "bad node shape (struct)" $TMPD/ache-corrupt.err || { echo "FAIL structnotype $cmd rc=$rc"; exit 1; }
done
printf 'struct P { x: int }\nenum E { A, B(int) }\nfn f(a: int, b: int) -> int { return b }\nfn main() { print(f(1, 2)) }\n' > $TMPD/ache-shapes.ache
./seed/ache pack $TMPD/ache-shapes.ache $TMPD/ache-shapes.acheb > /dev/null
./seed/ache info $TMPD/ache-shapes.acheb > /dev/null
# "?." only ever sits inside a field node (a?.b): a bare try
# "?." as a let initializer is not pack output, while the
# field-wrapped form loads
printf '\211\101\103\110\105\015\012\032\005\000\003\002\010\140\354\136\151\001\030\002\335\237\203\003\011\267\320\144\341\003\001\170\002\077\056\001\141\000\000\001\001\000\001\005\000\001\001\001\001\020\000\001\001\002\001\022\000\001\001\003\000\000\000\000\000\000\000\000\000\004' > $TMPD/ache-trydotbare.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\012\175\103\021\242\001\036\224\064\045\140\003\011\041\340\143\226\004\001\170\001\142\002\077\056\001\141\000\000\001\001\000\001\005\000\001\001\001\001\014\000\001\001\002\001\020\000\001\001\003\001\022\000\001\001\004\000\000\000\000\000\000\000\000\000\005' > $TMPD/ache-trydotfield.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd $TMPD/ache-trydotbare.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "bad node shape (let)" $TMPD/ache-corrupt.err || { echo "FAIL trydotbare $cmd rc=$rc"; exit 1; }
done
./seed/ache info $TMPD/ache-trydotfield.acheb > /dev/null
# a range ".." is only ever a for iterable: a bare range as a
# let initializer and a range nested in another range's bound
# are not pack output, while the for form loads
printf '\211\101\103\110\105\015\012\032\005\000\003\002\017\267\366\277\144\001\052\226\072\376\213\003\011\015\201\155\170\005\004\155\141\151\156\001\170\002\056\056\001\061\001\063\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\005\000\001\001\002\001\016\000\001\001\003\002\023\000\001\001\004\000\023\000\001\001\005\000\000\000\000\000\000\000\000\000\007' > $TMPD/ache-rangelet.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\021\226\164\275\127\001\074\273\373\151\212\003\011\260\375\334\006\006\004\155\141\151\156\001\151\002\056\056\001\060\001\063\001\065\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\007\000\001\001\002\002\016\000\001\001\003\002\016\000\001\001\003\002\023\000\001\001\004\000\023\000\001\001\005\000\023\000\001\001\006\000\004\000\001\001\000\000\000\000\000\000\000\000\000\000\012' > $TMPD/ache-rangenested.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd $TMPD/ache-rangelet.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "bad node shape (let)" $TMPD/ache-corrupt.err || { echo "FAIL rangelet $cmd rc=$rc"; exit 1; }
    rc=0; ./seed/ache $cmd $TMPD/ache-rangenested.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "bad node shape (bin)" $TMPD/ache-corrupt.err || { echo "FAIL rangenested $cmd rc=$rc"; exit 1; }
done
printf 'fn main() { for i in 0..3 { print(i) } }\n' > $TMPD/ache-rangefor.ache
./seed/ache pack $TMPD/ache-rangefor.ache $TMPD/ache-rangefor.acheb > /dev/null
./seed/ache info $TMPD/ache-rangefor.acheb > /dev/null
# an assignment target is an ident or a field/index chain rooted
# at one: 1 = 2 and f().x += 1 are not pack output, while a
# deep chain target loads
printf '\211\101\103\110\105\015\012\032\005\000\003\002\014\014\077\022\155\001\052\375\236\364\054\003\011\015\201\155\170\004\004\155\141\151\156\001\075\001\061\001\062\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\016\000\001\001\002\002\023\000\001\001\003\000\023\000\001\001\004\000\000\000\000\000\000\000\000\000\007' > $TMPD/ache-assignlit.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\017\175\077\344\036\001\066\163\165\073\074\003\011\012\254\325\237\005\004\155\141\151\156\002\053\075\001\170\001\146\001\061\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\016\000\001\001\002\002\014\000\001\001\003\001\013\000\001\001\000\001\022\000\001\001\004\000\023\000\001\001\005\000\000\000\000\000\000\000\000\000\011' > $TMPD/ache-assigncallbase.acheb
for cmd in info dump; do
    for f in assignlit assigncallbase; do
        rc=0; ./seed/ache $cmd $TMPD/ache-$f.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
        [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "bad node shape (bin)" $TMPD/ache-corrupt.err || { echo "FAIL $f $cmd rc=$rc"; exit 1; }
    done
done
printf 'struct P { x: int }\nstruct Q { p: P }\nfn main() { let mut a = Q(P(1)) a.p.x += 2 print(a.p.x) }\n' > $TMPD/ache-assignchain.ache
./seed/ache pack $TMPD/ache-assignchain.ache $TMPD/ache-assignchain.acheb > /dev/null
./seed/ache info $TMPD/ache-assignchain.acheb > /dev/null
# a wildcard match arm is last: match 1 { _ => 1, 1 => 2 } is
# not pack output, while the same arms with _ last load fine
printf '\211\101\103\110\105\015\012\032\005\000\003\002\022\205\123\217\015\001\124\212\001\014\150\003\011\251\071\261\001\005\004\155\141\151\156\005\160\162\151\156\164\001\061\001\137\001\062\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\013\000\001\001\000\002\022\000\001\001\002\000\033\000\001\001\000\003\023\000\001\001\003\000\034\000\001\001\000\002\022\000\001\001\004\000\023\000\001\001\003\000\034\000\001\001\000\002\023\000\001\001\003\000\023\000\001\001\005\000\000\000\000\000\000\000\000\000\016' > $TMPD/ache-wildnotlast.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd $TMPD/ache-wildnotlast.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "bad node shape (match)" $TMPD/ache-corrupt.err || { echo "FAIL wildnotlast $cmd rc=$rc"; exit 1; }
done
printf 'fn main() { print(match 1 { 1 => 10, _ => 20 }) }\n' > $TMPD/ache-wildlast.ache
./seed/ache pack $TMPD/ache-wildlast.ache $TMPD/ache-wildlast.acheb > /dev/null
./seed/ache info $TMPD/ache-wildlast.acheb > /dev/null
# varints must be canonical (shortest form): a section count of 3
# spelled 0x83 0x00 is corrupt for info and dump alike
# rebuild with the extra byte inserted after the header
{ head -c 10 $TMPD/ache-fib.acheb; printf '\203\000'; tail -c +12 $TMPD/ache-fib.acheb; } > $TMPD/ache-padvarint.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd $TMPD/ache-padvarint.acheb > $TMPD/ache-corrupt.out 2> $TMPD/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s $TMPD/ache-corrupt.out ] && grep -q "non-canonical varint" $TMPD/ache-corrupt.err || { echo "FAIL padvarint $cmd rc=$rc"; exit 1; }
done
# many shallow unary ops must not trip the nesting limit
{ echo 'fn main() {'; i=0; while [ $i -lt 300 ]; do echo '    print(-1)'; i=$((i+1)); done; echo '}'; } > $TMPD/ache-unary.ache
./seed/ache parse $TMPD/ache-unary.ache > /dev/null
# compiler written in Ache: lexer and parser must match the seed exactly
# (the fixture is named explicitly: examples/*.ache is the
# runnable set and must not sweep it in, but its lex/parse
# differential coverage stays)
./seed/ache emit-c compiler/lex.ache > $TMPD/ache-lex.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-lex $TMPD/ache-lex.c
./seed/ache emit-c compiler/parse.ache > $TMPD/ache-parse.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-parse $TMPD/ache-parse.c
for f in examples/*.ache examples/vision/hello.ache compiler/*.ache; do
    ./seed/ache lex "$f" > $TMPD/ache-seed.tokens
    $TMPD/ache-lex "$f" > $TMPD/ache-self.tokens
    diff $TMPD/ache-seed.tokens $TMPD/ache-self.tokens
    ./seed/ache parse "$f" > $TMPD/ache-seed.ast
    $TMPD/ache-parse "$f" > $TMPD/ache-self.ast
    diff $TMPD/ache-seed.ast $TMPD/ache-self.ast
done
expect_fail 1 "ache parser accepted bad syntax" $TMPD/ache-parse $TMPD/ache-bad3.ache 2>/dev/null
printf 'fn main() { print("a\\"b\\\\c") }\n' > $TMPD/ache-esc.ache
./seed/ache parse $TMPD/ache-esc.ache > $TMPD/ache-seed.ast
$TMPD/ache-parse $TMPD/ache-esc.ache > $TMPD/ache-self.ast
diff $TMPD/ache-seed.ast $TMPD/ache-self.ast
# a raw newline inside a string is unterminated, in seed and Ache alike
printf 'fn main() { print("a\nb") }\n' > $TMPD/ache-rawnl.ache
expect_fail 1 "ache parser accepted raw newline in string" $TMPD/ache-parse $TMPD/ache-rawnl.ache 2>/dev/null
expect_fail 1 "ache lexer accepted raw newline in string" $TMPD/ache-lex $TMPD/ache-rawnl.ache > /dev/null 2>&1
# only \n \t \r \\ \" are valid escapes: anything else is a lex error
# in seed and Ache alike, never passed through to the generated C
printf 'fn main() { print("a\\qb") }\n' > $TMPD/ache-badesc.ache
expect_fail 1 "seed lexer accepted bad escape" ./seed/ache lex $TMPD/ache-badesc.ache > /dev/null 2>&1
expect_fail 1 "ache lexer accepted bad escape" $TMPD/ache-lex $TMPD/ache-badesc.ache > /dev/null 2>&1
expect_fail 1 "ache parser accepted bad escape" $TMPD/ache-parse $TMPD/ache-badesc.ache > /dev/null 2>&1
# a UTF-8 BOM is skipped, and characters outside the operator whitelist
# are lex errors: seed and Ache lexer agree on stdout, stderr and exit
printf '\357\273\277fn main() { print(1) }\n' > $TMPD/ache-bom.ache
./seed/ache lex $TMPD/ache-bom.ache > $TMPD/ache-seed.tokens
$TMPD/ache-lex $TMPD/ache-bom.ache > $TMPD/ache-self.tokens
diff $TMPD/ache-seed.tokens $TMPD/ache-self.tokens
for bad in '@' '$' '#' '`' '\\'; do
    printf 'fn main() { print(%s) }\n' "$bad" > $TMPD/ache-badchar.ache
    se=0; ./seed/ache lex $TMPD/ache-badchar.ache > $TMPD/ache-seed.out 2> $TMPD/ache-seed.err || se=$?
    ee=0; $TMPD/ache-lex $TMPD/ache-badchar.ache > $TMPD/ache-self.out 2> $TMPD/ache-self.err || ee=$?
    [ $se -eq 1 ] && [ $ee -eq 1 ] || { echo "FAIL bad char exit: $bad ($se/$ee)"; exit 1; }
    [ ! -s $TMPD/ache-seed.out ] && [ ! -s $TMPD/ache-self.out ] || { echo "FAIL bad char stdout not empty: $bad"; exit 1; }
    diff $TMPD/ache-seed.err $TMPD/ache-self.err
done
# control bytes in source text are escaped at display time: a
# string literal can hold ESC/BEL/DEL, and lex/parse/dump output
# or a diagnostic quoting the token must not hand them raw to
# the terminal (OSC 52 clipboard writes included). Seed and
# Ache tools agree byte for byte; the string value is untouched.
printf 'fn main() { print("A\033]52;c;aGVsbG8=\007B\177C") }\n' > $TMPD/ache-ctrl.ache
./seed/ache lex $TMPD/ache-ctrl.ache > $TMPD/ache-seed.tokens
$TMPD/ache-lex $TMPD/ache-ctrl.ache > $TMPD/ache-self.tokens
diff $TMPD/ache-seed.tokens $TMPD/ache-self.tokens
grep -qF 'A\x1b]52;c;aGVsbG8=\x07B\x7fC' $TMPD/ache-seed.tokens || { echo "FAIL lex control bytes not escaped"; exit 1; }
if grep -q "$(printf '\033')" $TMPD/ache-seed.tokens; then echo "FAIL lex raw ESC"; exit 1; fi
./seed/ache parse $TMPD/ache-ctrl.ache > $TMPD/ache-seed.ast
$TMPD/ache-parse $TMPD/ache-ctrl.ache > $TMPD/ache-self.ast
diff $TMPD/ache-seed.ast $TMPD/ache-self.ast
if grep -q "$(printf '\033')" $TMPD/ache-seed.ast; then echo "FAIL parse raw ESC"; exit 1; fi
./seed/ache pack $TMPD/ache-ctrl.ache $TMPD/ache-ctrl.acheb > /dev/null
./seed/ache dump $TMPD/ache-ctrl.acheb > $TMPD/ache-ctrl.dump
diff $TMPD/ache-seed.ast $TMPD/ache-ctrl.dump
printf 'fn main("A\033[31m") { }\n' > $TMPD/ache-ctrl2.ache
se=0; ./seed/ache parse $TMPD/ache-ctrl2.ache > /dev/null 2> $TMPD/ache-seed.err || se=$?
ee=0; $TMPD/ache-parse $TMPD/ache-ctrl2.ache > /dev/null 2> $TMPD/ache-self.err || ee=$?
[ $se -eq 1 ] && [ $ee -eq 1 ] || { echo "FAIL ctrl die exit ($se/$ee)"; exit 1; }
diff $TMPD/ache-seed.err $TMPD/ache-self.err
grep -qF 'A\x1b[31m' $TMPD/ache-seed.err || { echo "FAIL die control bytes not escaped"; exit 1; }
printf 'fn main() { \033 }\n' > $TMPD/ache-ctrl3.ache
se=0; ./seed/ache lex $TMPD/ache-ctrl3.ache > /dev/null 2> $TMPD/ache-seed.err || se=$?
ee=0; $TMPD/ache-lex $TMPD/ache-ctrl3.ache > /dev/null 2> $TMPD/ache-self.err || ee=$?
[ $se -eq 1 ] && [ $ee -eq 1 ] || { echo "FAIL ctrl bad char exit ($se/$ee)"; exit 1; }
diff $TMPD/ache-seed.err $TMPD/ache-self.err
grep -qF "unexpected character '\\x1b'" $TMPD/ache-seed.err || { echo "FAIL unexpected char not escaped"; exit 1; }
printf 'fn main() { print("\\\033") }\n' > $TMPD/ache-ctrl4.ache
se=0; ./seed/ache lex $TMPD/ache-ctrl4.ache > /dev/null 2> $TMPD/ache-seed.err || se=$?
ee=0; $TMPD/ache-lex $TMPD/ache-ctrl4.ache > /dev/null 2> $TMPD/ache-self.err || ee=$?
[ $se -eq 1 ] && [ $ee -eq 1 ] || { echo "FAIL ctrl bad escape exit ($se/$ee)"; exit 1; }
diff $TMPD/ache-seed.err $TMPD/ache-self.err
grep -qF "invalid escape sequence '\\\\x1b'" $TMPD/ache-seed.err || grep -qF 'x1b' $TMPD/ache-seed.err || { echo "FAIL invalid escape not escaped"; exit 1; }
# escaping must stay linear: a 200k literal (clean, and with one
# ESC near the end) lexes fast in the Ache tools too -- rebuilding
# the displayed text byte by byte used to copy the whole prefix
# every step and OOM on exactly this shape
awk 'BEGIN { printf "fn main() { print(\""; for (i = 0; i < 200000; i++) printf "a"; printf "\") }\n" }' > $TMPD/ache-longlit.ache
./seed/ache lex $TMPD/ache-longlit.ache > $TMPD/ache-seed.tokens
$TO $TMPD/ache-lex $TMPD/ache-longlit.ache > $TMPD/ache-self.tokens
diff $TMPD/ache-seed.tokens $TMPD/ache-self.tokens
awk 'BEGIN { printf "fn main() { print(\""; for (i = 0; i < 200000; i++) printf "a"; printf "\033b\") }\n" }' > $TMPD/ache-longlit.ache
./seed/ache lex $TMPD/ache-longlit.ache > $TMPD/ache-seed.tokens
$TO $TMPD/ache-lex $TMPD/ache-longlit.ache > $TMPD/ache-self.tokens
diff $TMPD/ache-seed.tokens $TMPD/ache-self.tokens
grep -qF '\x1bb' $TMPD/ache-self.tokens || { echo "FAIL long literal ESC not escaped"; exit 1; }
# a NUL byte anywhere (comment, string, identifier) is a lex error,
# never silent truncation: read_file must fail like the seed lexer
for nulsrc in '// hi\0there\nfn main() {}\n' \
              'fn main() { print("a\0b") }\n' \
              'fn ma\0in() {}\n'; do
    printf "$nulsrc" > $TMPD/ache-nul.ache
    se=0; ./seed/ache lex $TMPD/ache-nul.ache > $TMPD/ache-seed.out 2> $TMPD/ache-seed.err || se=$?
    ee=0; $TMPD/ache-lex $TMPD/ache-nul.ache > $TMPD/ache-self.out 2> $TMPD/ache-self.err || ee=$?
    [ $se -eq 1 ] && [ $ee -eq 1 ] || { echo "FAIL NUL exit ($se/$ee)"; exit 1; }
    [ ! -s $TMPD/ache-seed.out ] && [ ! -s $TMPD/ache-self.out ] || { echo "FAIL NUL stdout not empty"; exit 1; }
    diff $TMPD/ache-seed.err $TMPD/ache-self.err
done
# read_file on a NUL-bearing data file names the file, not "source"
printf 'a\0b' > $TMPD/ache-nuldata.bin
printf 'fn main() { print(read_file("%s/ache-nuldata.bin")) }\n' "$TMPD" > $TMPD/ache-nuldata.ache
./seed/ache emit-c $TMPD/ache-nuldata.ache > $TMPD/ache-nuldata.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-nuldata $TMPD/ache-nuldata.c
err=$($TMPD/ache-nuldata 2>&1 >/dev/null) || true
[ "$err" = "error: NUL byte in $TMPD/ache-nuldata.bin" ] || { echo "FAIL read_file NUL message: $err"; exit 1; }
printf 'fn main() { print("a\\tb\\rc") }\n' > $TMPD/ache-escapes.ache
./seed/ache emit-c $TMPD/ache-escapes.ache > $TMPD/ache-escapes.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-escapes $TMPD/ache-escapes.c
out=$($TMPD/ache-escapes | od -An -c | tr -d ' \n') || { echo "FAIL tab/cr escapes (rc=$?)"; exit 1; }
[ "$out" = 'a\tb\rc\n' ] || { echo "FAIL tab/cr escapes"; exit 1; }
# check command: accepts runnable programs, rejects name errors
for f in examples/arrays.ache examples/enums.ache examples/fib.ache \
         examples/globals.ache examples/hello.ache examples/io.ache \
         examples/maps.ache \
         examples/match.ache examples/strings.ache examples/structs.ache \
         examples/types.ache \
         compiler/lex.ache compiler/parse.ache; do
    ./seed/ache check "$f" > /dev/null
done
printf 'fn main() { print(nope) }\n' > $TMPD/ache-undef.ache
expect_fail 1 "undefined name accepted" ./seed/ache check $TMPD/ache-undef.ache 2>/dev/null
printf 'fn main() { let x = 1\n x = 2 }\n' > $TMPD/ache-immut.ache
expect_fail 1 "immutable assignment accepted" ./seed/ache check $TMPD/ache-immut.ache 2>/dev/null
# checker written in Ache must match the seed check command exactly:
# stdout, stderr and exit code, on every source file and on bad programs
./seed/ache emit-c compiler/check.ache > $TMPD/ache-check.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-check $TMPD/ache-check.c
check_diff() {
    se=0; $TO ./seed/ache check "$1" > $TMPD/ache-seed.out 2> $TMPD/ache-seed.err || se=$?
    ee=0; $TO $TMPD/ache-check "$1" > $TMPD/ache-self.out 2> $TMPD/ache-self.err || ee=$?
    if [ $se -ne $ee ]; then echo "FAIL check exit differs: $1"; exit 1; fi
    # Equal is not enough: both sides crashing, hanging or missing
    # identically must not pass. Fixtures exist, so 2 (usage/IO) is
    # a harness error here too; only 0 (accept) and 1 (reject) pass.
    [ $se -le 1 ] || { echo "FAIL check exit not clean: $1 (rc=$se)"; exit 1; }
    diff $TMPD/ache-seed.out $TMPD/ache-self.out
    diff $TMPD/ache-seed.err $TMPD/ache-self.err
}
for f in examples/*.ache examples/vision/hello.ache compiler/*.ache; do check_diff "$f"; done
# diverging bodies satisfy definite return: while-true with no
# escaping break, exit(...), and an if whose taken branch returns
printf 'fn f() -> int { while true { return 1 } } fn main() { print(f()) }\n' > $TMPD/ache-div1.ache
printf 'fn f() -> int { exit(1) } fn main() { print(f()) }\n' > $TMPD/ache-div2.ache
printf 'fn f() -> int { if true { return 1 } } fn main() { print(f()) }\n' > $TMPD/ache-div3.ache
printf 'fn f() -> int { if false { print(1) } else { return 2 } } fn main() { print(f()) }\n' > $TMPD/ache-div4.ache
printf 'fn f() -> int { while true { for i in 0..3 { break } return 1 } } fn main() { print(f()) }\n' > $TMPD/ache-div5.ache
printf 'fn f() -> int { while true { break } } fn main() { print(f()) }\n' > $TMPD/ache-div6.ache
printf 'fn f() -> int { if false { return 1 } } fn main() { print(f()) }\n' > $TMPD/ache-div7.ache
for n in 1 2 3 4 5 6 7; do check_diff $TMPD/ache-div$n.ache; done
for n in 1 2 3 4 5; do ./seed/ache check $TMPD/ache-div$n.ache > /dev/null || { echo "FAIL diverging body $n rejected"; exit 1; }; done
expect_fail 1 "while-true break accepted as returning" ./seed/ache check $TMPD/ache-div6.ache 2>/dev/null
expect_fail 1 "if-false return accepted as returning" ./seed/ache check $TMPD/ache-div7.ache 2>/dev/null
# accepted diverging bodies must also emit -Werror-clean C: the
# exit builtin is noreturn, so an exit-only body is not a
# missing return in C either
for n in 1 2 3 4 5; do
    ./seed/ache emit-c $TMPD/ache-div$n.ache > $TMPD/ache-div$n.c
    cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-div$n $TMPD/ache-div$n.c
done
out=$($TMPD/ache-div3) || { echo "FAIL diverging if-true value (rc=$?)"; exit 1; }
[ "$out" = "1" ] || { echo "FAIL diverging if-true value"; exit 1; }
out=$($TMPD/ache-div4) || { echo "FAIL diverging if-false value (rc=$?)"; exit 1; }
[ "$out" = "2" ] || { echo "FAIL diverging if-false value"; exit 1; }
expect_fail 1 "diverging exit body" $TMPD/ache-div2
# the smallest int is spellable: magnitude 2^63 directly under a
# unary minus, decimal or hex, in expressions and match patterns;
# bare, overshot, or after a binary minus it stays out of range,
# and the two spellings duplicate as match arms
printf 'fn main() { print(-9223372036854775808) print(-0x8000000000000000) }\n' > $TMPD/ache-minint1.ache
printf 'fn main() { print(9223372036854775808) }\n' > $TMPD/ache-minint2.ache
printf 'fn main() { print(-9223372036854775809) }\n' > $TMPD/ache-minint3.ache
printf 'fn main() { print(-0x8000000000000001) }\n' > $TMPD/ache-minint4.ache
printf 'fn main() { print(0 - 9223372036854775808) }\n' > $TMPD/ache-minint5.ache
printf 'fn main() { let x = -9223372036854775808 print(match x { -0x8000000000000000 => 7, _ => 8 }) }\n' > $TMPD/ache-minint6.ache
printf 'fn main() { let x = 0 print(match x { -9223372036854775808 => 1, -0x8000000000000000 => 2, _ => 3 }) }\n' > $TMPD/ache-minint7.ache
for n in 1 2 3 4 5 6 7; do check_diff $TMPD/ache-minint$n.ache; done
./seed/ache check $TMPD/ache-minint1.ache > /dev/null || { echo "FAIL smallest int rejected"; exit 1; }
./seed/ache check $TMPD/ache-minint6.ache > /dev/null || { echo "FAIL smallest int pattern rejected"; exit 1; }
for n in 2 3 4 5 7; do expect_fail 1 "minint$n accepted" ./seed/ache check $TMPD/ache-minint$n.ache 2>/dev/null; done
./seed/ache emit-c $TMPD/ache-minint1.ache > $TMPD/ache-minint.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-minint $TMPD/ache-minint.c
out=$($TMPD/ache-minint) || { echo "FAIL smallest int value (rc=$?)"; exit 1; }
[ "$out" = "-9223372036854775808
-9223372036854775808" ] || { echo "FAIL smallest int value"; $TMPD/ache-minint; exit 1; }
./seed/ache emit-c $TMPD/ache-minint6.ache > $TMPD/ache-minint6.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-minint6 $TMPD/ache-minint6.c
out=$($TMPD/ache-minint6) || { echo "FAIL smallest int match (rc=$?)"; exit 1; }
[ "$out" = "7" ] || { echo "FAIL smallest int match"; exit 1; }
printf 'fn main() { print(nope) }\n' > $TMPD/ache-neg1.ache
printf 'fn f(a: int) -> int { return a }\nfn main() { print(f("s")) }\n' > $TMPD/ache-neg2.ache
printf 'fn main() { let xs = [1, "a"] }\n' > $TMPD/ache-neg3.ache
printf 'fn main() { continue }\n' > $TMPD/ache-neg4.ache
printf 'enum E { A, B(int) }\nfn main() { let e = E.C(1) }\n' > $TMPD/ache-neg5.ache
printf 'fn f() { print(1) } fn main() { let x = f() print(x) }\n' > $TMPD/ache-neg6.ache
printf 'fn f() -> string { return "s" } fn g(x: int) -> int { return x } fn main() { print(g(f())) }\n' > $TMPD/ache-neg7.ache
printf 'fn f(a: int, a: int) -> int { return a } fn main() { print(f(1, 2)) }\n' > $TMPD/ache-neg8.ache
printf 'fn main() { print(main()) }\n' > $TMPD/ache-neg9.ache
printf 'fn f() { print(1) } fn main() { print(f()) }\n' > $TMPD/ache-neg10.ache
printf 'enum E { A, B } fn main() { print(E.A) }\n' > $TMPD/ache-neg11.ache
printf 'fn f() { print(1) } let x = f() fn main() { print(1) }\n' > $TMPD/ache-neg12.ache
printf 'let x = 1 let x = 2 fn main() { print(x) }\n' > $TMPD/ache-neg13.ache
printf 'let print = 1 fn main() { print(1) }\n' > $TMPD/ache-neg14.ache
printf 'fn f() -> int { return 1 } let f = 2 fn main() { print(f) }\n' > $TMPD/ache-neg15.ache
printf 'let x = nope fn main() { print(x) }\n' > $TMPD/ache-neg16.ache
printf 'fn main() { if 1 { print(1) } }\n' > $TMPD/ache-neg17.ache
printf 'fn main() { while "s" { break } }\n' > $TMPD/ache-neg18.ache
printf 'fn main() { for x in 5 { print(x) } }\n' > $TMPD/ache-neg19.ache
printf 'enum S { A } enum C { R } fn f() -> S { return C.R } fn main() { print(1) }\n' > $TMPD/ache-neg20.ache
printf 'enum E { A(int), B } fn main() { let e = E.A("s") }\n' > $TMPD/ache-neg21.ache
printf 'enum E { A(int), B } fn main() { let e = E.B() }\n' > $TMPD/ache-neg22.ache
printf 'fn f() -> int { return 1 } fn main() { let f = 2 print(f()) }\n' > $TMPD/ache-neg23.ache
printf 'fn main() { print(!1) }\n' > $TMPD/ache-neg24.ache
printf 'fn main() { let x = 1 print(x.y) }\n' > $TMPD/ache-neg25.ache
printf 'fn main() { let mut b = true b += true }\n' > $TMPD/ache-neg26.ache
printf 'fn main() { eprint([1, 2]) }\n' > $TMPD/ache-neg27.ache
printf 'enum S { A } enum C { R } struct P { s: S } fn main() { let p = P(C.R) }\n' > $TMPD/ache-neg28.ache
printf 'fn main() { p.x = 1 }\n' > $TMPD/ache-neg29.ache
printf 'fn f(a0: int, a1: int, a2: int, a3: int, a4: int, a5: int, a6: int, a7: int, a8: int, a9: int, a10: int, a11: int, a12: int, a13: int, a14: int, a15: int, a16: int, a17: int, a18: int, a19: int) -> int { return a19 } fn main() { print(f(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19)) }\n' > $TMPD/ache-manyparams.ache
{ printf 'fn main() { print(1'; i=0; while [ $i -lt 600 ]; do printf '+1'; i=$((i+1)); done; printf ') }\n'; } > $TMPD/ache-deep.ache
printf 'enum E { A(int), B } fn main() { let e = E.B print(match e { E.A(v) => v }) }\n' > $TMPD/ache-neg30.ache
printf 'fn main() { print(match 1 { 1 => 10, _ => "s" }) }\n' > $TMPD/ache-neg31.ache
printf 'fn main() { print(match 1 { _ => 1, 1 => 2 }) }\n' > $TMPD/ache-neg32.ache
printf 'struct P { x: int } struct P { y: int } fn main() { print(1) }\n' > $TMPD/ache-neg33.ache
printf 'struct P { x: int, x: string } fn main() { print(1) }\n' > $TMPD/ache-neg34.ache
printf 'enum E { A, A } fn main() { print(1) }\n' > $TMPD/ache-neg35.ache
printf 'fn f() -> int { let x = 1 } fn main() { print(f()) }\n' > $TMPD/ache-neg36.ache
printf 'fn f(a) -> int { return a } fn main() { print(f(1)) }\n' > $TMPD/ache-neg37.ache
printf 'fn main() -> string { return "s" }\n' > $TMPD/ache-neg38.ache
printf 'struct P { x: int } enum E { A(P) } fn main() { print(1) }\n' > $TMPD/ache-neg39.ache
printf 'struct P { x: int } fn P() -> int { return 1 } fn main() { print(1) }\n' > $TMPD/ache-neg40.ache
printf 'fn main() { print(match [1] { _ => 1 }) }\n' > $TMPD/ache-neg41.ache
printf 'fn main() { print(match 1 { }) }\n' > $TMPD/ache-neg42.ache
printf 'enum E { A, B } fn main() { let e = E.A print(match e { E.A => 1, E.A => 2, _ => 0 }) }\n' > $TMPD/ache-neg43.ache
printf 'fn main() { print(match 1 { x => x, _ => 0 }) }\n' > $TMPD/ache-neg44.ache
printf 'fn main() { print(match 1 { "a" => 1, _ => 0 }) }\n' > $TMPD/ache-neg45.ache
printf 'fn main() { print(match 1 { 1 => 1, 1 => 2, _ => 0 }) }\n' > $TMPD/ache-neg46.ache
printf 'fn f() -> int { return b }\nlet a = f()\nlet b = 42\nfn main() { print(a) }\n' > $TMPD/ache-neg47.ache
printf 'fn f(b: int) -> int { return b }\nlet a = f(7)\nlet b = 42\nfn main() { print(a) }\n' > $TMPD/ache-neg48.ache
printf 'fn g() -> int { return b }\nfn f() -> int { return g() }\nlet a = f()\nlet b = 42\nfn main() { print(a) }\n' > $TMPD/ache-neg49.ache
# nil has no type yet: every context must reject it, seed and Ache alike
printf 'fn f(s: string) -> string { return s } fn main() { print(len(f(nil))) }\n' > $TMPD/ache-neg50.ache
printf 'fn main() { let x = nil print(x) }\n' > $TMPD/ache-neg51.ache
printf 'let x = nil fn main() { print(x) }\n' > $TMPD/ache-neg52.ache
printf 'fn main() { print(nil) }\n' > $TMPD/ache-neg53.ache
printf 'fn main() { print(len(nil)) }\n' > $TMPD/ache-neg54.ache
printf 'fn main() { let mut s = "a" s += nil print(s) }\n' > $TMPD/ache-neg55.ache
printf 'fn main() { let xs = ["a", nil] print(xs[0]) }\n' > $TMPD/ache-neg56.ache
printf 'fn f() -> string { return nil } fn main() { print(f()) }\n' > $TMPD/ache-neg57.ache
# a range is only a for iterable; a struct cannot contain itself
printf 'fn main() { let x = 1..5 print(x) }\n' > $TMPD/ache-neg58.ache
printf 'fn main() { for i in (1..3)..9 { print(i) } }\n' > $TMPD/ache-neg59.ache
printf 'struct A { a: A } fn main() { print(1) }\n' > $TMPD/ache-neg60.ache
printf 'struct A { b: B } struct B { a: A } fn main() { print(1) }\n' > $TMPD/ache-neg61.ache
# a range nested inside the iterable (array literal, call argument)
# is not the iterable itself and must not consume the permission
printf 'fn main() { for i in [1..3] { print(i) } }\n' > $TMPD/ache-neg62.ache
printf 'fn f(x: int) -> int { return x } fn main() { for i in [f(1..3)] { print(i) } }\n' > $TMPD/ache-neg63.ache
for f in $TMPD/ache-neg1.ache $TMPD/ache-neg2.ache $TMPD/ache-neg3.ache \
         $TMPD/ache-neg4.ache $TMPD/ache-neg5.ache $TMPD/ache-neg6.ache \
         $TMPD/ache-neg7.ache $TMPD/ache-neg8.ache $TMPD/ache-neg9.ache \
         $TMPD/ache-neg10.ache $TMPD/ache-neg11.ache $TMPD/ache-neg12.ache \
         $TMPD/ache-neg13.ache $TMPD/ache-neg14.ache $TMPD/ache-neg15.ache \
         $TMPD/ache-neg16.ache $TMPD/ache-neg17.ache $TMPD/ache-neg18.ache \
         $TMPD/ache-neg19.ache $TMPD/ache-neg20.ache $TMPD/ache-neg21.ache \
         $TMPD/ache-neg22.ache $TMPD/ache-neg23.ache $TMPD/ache-neg24.ache \
         $TMPD/ache-neg25.ache $TMPD/ache-neg26.ache $TMPD/ache-neg27.ache \
         $TMPD/ache-neg28.ache $TMPD/ache-neg29.ache \
         $TMPD/ache-manyparams.ache $TMPD/ache-deep.ache $TMPD/ache-neg30.ache \
         $TMPD/ache-neg31.ache $TMPD/ache-neg32.ache $TMPD/ache-neg33.ache \
         $TMPD/ache-neg34.ache $TMPD/ache-neg35.ache $TMPD/ache-neg36.ache \
         $TMPD/ache-neg37.ache $TMPD/ache-neg38.ache $TMPD/ache-neg39.ache \
         $TMPD/ache-neg40.ache $TMPD/ache-neg41.ache $TMPD/ache-neg42.ache \
         $TMPD/ache-neg43.ache $TMPD/ache-neg44.ache $TMPD/ache-neg45.ache \
         $TMPD/ache-neg46.ache $TMPD/ache-neg47.ache $TMPD/ache-neg48.ache $TMPD/ache-neg49.ache \
         $TMPD/ache-neg50.ache $TMPD/ache-neg51.ache $TMPD/ache-neg52.ache \
         $TMPD/ache-neg53.ache $TMPD/ache-neg54.ache $TMPD/ache-neg55.ache \
         $TMPD/ache-neg56.ache $TMPD/ache-neg57.ache $TMPD/ache-neg58.ache $TMPD/ache-neg59.ache \
         $TMPD/ache-neg60.ache $TMPD/ache-neg61.ache $TMPD/ache-neg62.ache \
         $TMPD/ache-neg63.ache; do check_diff "$f"; done
# review regressions: programs the checker must reject
reject() {
    printf '%s\n' "$2" > $TMPD/ache-reject.ache
    # Exactly rc 1: a crash (139) or hang (124) is not a rejection.
    rc=0; $TO ./seed/ache check $TMPD/ache-reject.ache 2>/dev/null || rc=$?
    if [ $rc -ne 1 ]; then echo "FAIL reject rc=$rc: $1"; exit 1; fi
}
reject "variant without payload" 'enum E { A(int), B } fn main() { let e = E.A() }'
reject "bare payload variant" 'enum E { A(int), B } fn main() { let e = E.A }'
reject "variant of other enum" 'enum A { X(int) } enum B { Y } fn main() { let b = B.X(1) }'
reject "duplicate type" 'struct P { x: int } struct P { y: int } fn main() { print(1) }'
reject "builtin argument type" 'fn main() { print(read_file(123)) }'
reject "join int array" 'fn main() { print(join([1, 2], ",")) }'
reject "map_set immutable" 'fn main() { let m = map_new() map_set(m, "k", 1) }'
reject "unknown field" 'struct P { x: int } fn main() { let p = P(1) print(p.zzz) }'
reject "struct field type" 'struct P { x: int } fn main() { let p = P("s") }'
reject "enum identity" 'enum S { A } enum C { R } fn f(s: S) -> int { return 1 } fn main() { print(f(C.R)) }'
reject "match not exhaustive" 'enum E { A(int), B } fn main() { let e = E.B print(match e { E.A(v) => v }) }'
reject "match arm types" 'fn main() { print(match 1 { 1 => 10, _ => "s" }) }'
reject "wildcard not last" 'fn main() { print(match 1 { _ => 1, 1 => 2 }) }'
reject "string ordering" 'fn main() { print("a" <= "b") }'
reject "float bitand" 'fn main() { print(1.5 & 2.5) }'
reject "float compound modulo" 'fn main() { let mut f = 5.5 f %= 2.0 }'
reject "string compound modulo" 'fn main() { let mut s = "a" s %= "b" }'
reject "bool compound modulo" 'fn main() { let mut b = true b %= true }'
reject "compound modulo float rhs" 'fn main() { let mut x = 5 x %= 2.0 }'
reject "if condition" 'fn main() { if 1 { print(1) } }'
reject "missing return" 'fn f() -> int { let x = 1 } fn main() { print(f()) }'
reject "reserved builtin" 'fn map_new() -> int { return 1 } fn main() { print(1) }'
reject "duplicate global" 'let x = 1 let x = 2 fn main() { print(x) }'
reject "global forward reference" 'let a = b let b = 1 fn main() { print(a) }'
reject "void match arm" 'fn main() { let mut xs = [1] match 1 { 1 => push(xs, 42), _ => push(xs, 0) } print(xs[0]) }'
reject "print match arm" 'fn main() { match 1 { 1 => print(42), _ => print(0) } }'
reject "nil argument" 'fn f(s: string) -> string { return s } fn main() { print(f(nil)) }'
reject "nil binding" 'fn main() { let x = nil print(x) }'
reject "int literal range" 'fn main() { print(99999999999999999999999) }'
reject "different enum comparison" 'enum S { A } enum C { A } fn main() { print(S.A == C.A) }'
reject "struct comparison" 'struct P { x: int } fn main() { print(P(1) == P(1)) }'
reject "bool match one arm" 'fn main() { print(match true { true => 1 }) }'
reject "call of literal" 'fn main() { print((1)(2)) }'
reject "call of call result" 'fn f() -> int { return 1 } fn main() { print(f()(2)) }'
reject "lambda" 'fn main() { let f = |x| x + 1 print(f(1)) }'
printf 'fn main() { let f = |x| x + 1 print(f(1)) }\n' > $TMPD/ache-lambda.ache
check_diff $TMPD/ache-lambda.ache
# a bad call target still checks its arguments first
printf 'fn main() { print((1)(nope)) }\n' > $TMPD/ache-badcallee.ache
check_diff $TMPD/ache-badcallee.ache
# a bare payload variant pattern would silently drop the payload;
# (_) is the explicit spelling, in seed and self-hosted checker alike
printf 'enum E { A(int), B } fn main() { let e = E.A(7) print(match e { E.A => 1, E.B => 2 }) }\n' > $TMPD/ache-barepat.ache
check_diff $TMPD/ache-barepat.ache
reject "bare payload pattern" 'enum E { A(int), B } fn main() { let e = E.A(7) print(match e { E.A => 1, E.B => 2 }) }'
# the diagnostic points at the offending arm, not the match, and
# names the (_) spelling
printf 'enum E { A(int), B }\nfn main() {\n    let e = E.A(7)\n    print(match e {\n        E.A => 1,\n        E.B => 2\n    })\n}\n' > $TMPD/ache-barepat2.ache
err=$(./seed/ache check $TMPD/ache-barepat2.ache 2>&1 >/dev/null) || true
case "$err" in
    "error 5:"*"(_) to ignore it: 'A'") ;;
    *) echo "FAIL bare payload diagnostic: $err"; exit 1 ;;
esac
check_diff $TMPD/ache-barepat2.ache
printf 'enum E { A(int), B } fn main() { let e = E.A(7) print(match e { E.A(_) => 1, E.B => 2 }) }\n' > $TMPD/ache-wildpat.ache
check_diff $TMPD/ache-wildpat.ache
# bool match with both arms is exhaustive without a wildcard
printf 'fn main() { print(match true { true => "yes", false => "no" }) print(match false { false => "no", true => "yes" }) }\n' > $TMPD/ache-boolmatch.ache
check_diff $TMPD/ache-boolmatch.ache
./seed/ache emit-c $TMPD/ache-boolmatch.ache > $TMPD/ache-boolmatch.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-boolmatch $TMPD/ache-boolmatch.c
out=$($TMPD/ache-boolmatch) || { echo "FAIL bool match exhaustive (rc=$?)"; exit 1; }
[ "$out" = "yes
no" ] || { echo "FAIL bool match exhaustive"; exit 1; }
# a bare expression statement discards its value explicitly, so it
# compiles under -Werror; it is still evaluated (assignment lands,
# and a trapping expression still traps)
printf 'struct P { x: int }\nfn main() { [1, 2] let mut x = 1 1 x P(1) "s" 1.5 true match 1 { 1 => 10, _ => 20 } x = 2 print(x) }\n' > $TMPD/ache-exprstmt.ache
./seed/ache emit-c $TMPD/ache-exprstmt.ache > $TMPD/ache-exprstmt.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-exprstmt $TMPD/ache-exprstmt.c
out=$($TMPD/ache-exprstmt) || { echo "FAIL expression statement (rc=$?)"; exit 1; }
[ "$out" = "2" ] || { echo "FAIL expression statement"; exit 1; }
check_diff $TMPD/ache-exprstmt.ache
printf 'fn main() { 1 / 0 print(1) }\n' > $TMPD/ache-exprtrap.ache
./seed/ache emit-c $TMPD/ache-exprtrap.ache > $TMPD/ache-exprtrap.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-exprtrap $TMPD/ache-exprtrap.c
expect_fail 1 "expression statement trap ran" $TMPD/ache-exprtrap > $TMPD/ache-exprtrap.out 2> $TMPD/ache-exprtrap.err
grep -q "division by zero" $TMPD/ache-exprtrap.err || { echo "FAIL expression statement trap message"; exit 1; }
# shadowing initializer reads the outer binding
printf 'fn main() { let x = 10 if true { let x = x + 1 print(x) } }\n' > $TMPD/ache-shadow.ache
./seed/ache emit-c $TMPD/ache-shadow.ache > $TMPD/ache-shadow.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-shadow $TMPD/ache-shadow.c
out=$($TMPD/ache-shadow) || { echo "FAIL shadow initializer (rc=$?)"; exit 1; }
[ "$out" = "11" ] || { echo "FAIL shadow initializer"; exit 1; }
# a shadowing declaration must not collide with a literal x_1 name
printf 'enum E { A(int), B }\nlet mut x = 100\nlet mut x_1 = 200\nfn main() { print(match E.A(7) { E.A(x) => x + x_1, E.B => 0 }) }\n' > $TMPD/ache-shadowcoll1.ache
./seed/ache emit-c $TMPD/ache-shadowcoll1.ache > $TMPD/ache-shadowcoll1.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-shadowcoll1 $TMPD/ache-shadowcoll1.c
out=$($TMPD/ache-shadowcoll1) || { echo "FAIL shadow collision match binder (rc=$?)"; exit 1; }
[ "$out" = "207" ] || { echo "FAIL shadow collision match binder"; exit 1; }
printf 'fn main() { let x_1 = 10 let x = 1 if true { let x = 2 print(x + x_1) } }\n' > $TMPD/ache-shadowcoll2.ache
./seed/ache emit-c $TMPD/ache-shadowcoll2.ache > $TMPD/ache-shadowcoll2.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-shadowcoll2 $TMPD/ache-shadowcoll2.c
out=$($TMPD/ache-shadowcoll2) || { echo "FAIL shadow collision local (rc=$?)"; exit 1; }
[ "$out" = "12" ] || { echo "FAIL shadow collision local"; exit 1; }
printf 'fn main() { let x = 1 if true { let x = 2 let x_1 = 10 print(x + x_1) } }\n' > $TMPD/ache-shadowcoll3.ache
./seed/ache emit-c $TMPD/ache-shadowcoll3.ache > $TMPD/ache-shadowcoll3.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-shadowcoll3 $TMPD/ache-shadowcoll3.c
out=$($TMPD/ache-shadowcoll3) || { echo "FAIL shadow collision reverse order (rc=$?)"; exit 1; }
[ "$out" = "12" ] || { echo "FAIL shadow collision reverse order"; exit 1; }
# emit-c failure leaves stdout empty
printf 'struct Node { next: Node }\nfn main() { print(1) }\n' > $TMPD/ache-cyclic.ache
expect_fail 1 "cyclic struct accepted" ./seed/ache emit-c $TMPD/ache-cyclic.ache > $TMPD/ache-cyclic.out 2>/dev/null
[ ! -s $TMPD/ache-cyclic.out ] || { echo "FAIL emit-c wrote partial output"; exit 1; }
# runtime traps: missing map key and out-of-range chr compile clean and trap
printf 'fn main() { let mut m = map_new() print(map_get(m, "nope")) }\n' > $TMPD/ache-mapmiss.ache
./seed/ache emit-c $TMPD/ache-mapmiss.ache > $TMPD/ache-mapmiss.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-mapmiss $TMPD/ache-mapmiss.c
expect_fail 1 "map_get missing key" $TMPD/ache-mapmiss 2>/dev/null
# chr(0) traps too: strings cannot hold NUL, so it must not silently
# become the empty string (same rule as read_file/read_line above).
for bad_chr in 0 256 -1; do
    printf 'fn main() { print(len(chr(%s))) }\n' "$bad_chr" > $TMPD/ache-chr.ache
    ./seed/ache emit-c $TMPD/ache-chr.ache > $TMPD/ache-chr.c
    cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-chr $TMPD/ache-chr.c
    rc=0; err=$($TMPD/ache-chr 2>&1 >/dev/null) || rc=$?
    [ $rc -eq 1 ] && [ "$err" = "chr out of range" ] || { echo "FAIL chr($bad_chr) rc=$rc err=$err"; exit 1; }
done
printf 'fn main() { print(len(chr(1))) print(len(chr(255))) }\n' > $TMPD/ache-chr.ache
./seed/ache emit-c $TMPD/ache-chr.ache > $TMPD/ache-chr.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-chr $TMPD/ache-chr.c
out=$($TMPD/ache-chr) || { echo "FAIL chr bounds (rc=$?)"; exit 1; }
[ "$out" = "1
1" ] || { echo "FAIL chr bounds"; exit 1; }
# deep non-tail recursion traps with a diagnostic instead of SIGSEGV;
# moderate recursion still runs (the guard is not a depth limit)
printf 'fn f(n: int) -> int { if n == 0 { return 0 } return f(n - 1) + len(str(n)) }\nfn main() { print(f(500000)) }\n' > $TMPD/ache-deep.ache
./seed/ache emit-c $TMPD/ache-deep.ache > $TMPD/ache-deep.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-deep $TMPD/ache-deep.c
rc=0; err=$($TO $TMPD/ache-deep 2>&1 >/dev/null) || rc=$?
[ $rc -eq 1 ] && [ "$err" = "stack overflow" ] || { echo "FAIL deep recursion rc=$rc err=$err"; exit 1; }
printf 'fn f(n: int) -> int { if n == 0 { return 0 } return f(n - 1) + 1 }\nfn main() { print(f(10000)) }\n' > $TMPD/ache-deep.ache
./seed/ache emit-c $TMPD/ache-deep.ache > $TMPD/ache-deep.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-deep $TMPD/ache-deep.c
out=$($TMPD/ache-deep) || { echo "FAIL moderate recursion (rc=$?)"; exit 1; }
[ "$out" = "10000" ] || { echo "FAIL moderate recursion"; exit 1; }
# out of memory is its own diagnostic: every prelude allocation is
# checked, so a failed malloc/realloc/calloc exits 1 with "out of
# memory" instead of segfaulting into the stack-overflow handler.
# ulimit -v is only enforced on Linux; elsewhere skip the run (the
# routing greps still pin all three wrappers into the prelude).
printf 'fn main() { let mut s = "x" let mut i = 0 while i < 40 { s = s + s i = i + 1 } print(len(s)) }\n' > $TMPD/ache-oom.ache
./seed/ache emit-c $TMPD/ache-oom.ache > $TMPD/ache-oom.c
grep -qx '#define malloc ache_xmalloc' $TMPD/ache-oom.c || { echo "FAIL malloc not routed to checked wrapper"; exit 1; }
grep -qx '#define calloc ache_xcalloc' $TMPD/ache-oom.c || { echo "FAIL calloc not routed to checked wrapper"; exit 1; }
grep -qx '#define realloc ache_xrealloc' $TMPD/ache-oom.c || { echo "FAIL realloc not routed to checked wrapper"; exit 1; }
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-oom $TMPD/ache-oom.c
if [ "$OS" = "Linux" ]; then
    rc=0; err=$( (ulimit -v 65536; exec $TO $TMPD/ache-oom) 2>&1 >/dev/null ) || rc=$?
    [ $rc -eq 1 ] && [ "$err" = "out of memory" ] || { echo "FAIL oom rc=$rc err=$err"; exit 1; }
    # the seed compiler itself is under the same rule: checking a
    # huge file under a tight address-space limit exits 1 with a
    # diagnostic, never a bare segfault
    awk 'BEGIN{print "fn main() {"; for(i=0;i<500000;i++) print "print(1)"; print "}"}' > $TMPD/ache-big.ache
    rc=0; err=$( (ulimit -v 32768; exec $TO ./seed/ache check $TMPD/ache-big.ache) 2>&1 >/dev/null ) || rc=$?
    [ $rc -eq 1 ] && [ "$err" = "error: out of memory" ] || { echo "FAIL seed oom rc=$rc err=$err"; exit 1; }
fi
# read_file loops instead of fseek/ftell: pipes and /proc work,
# a directory is an error, not an empty string
printf 'fn main() { print(read_file("/dev/stdin")) }\n' > $TMPD/ache-rfpipe.ache
./seed/ache emit-c $TMPD/ache-rfpipe.ache > $TMPD/ache-rfpipe.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-rfpipe $TMPD/ache-rfpipe.c
out=$(printf hello | $TMPD/ache-rfpipe) || { echo "FAIL read_file pipe (rc=$?)"; exit 1; }
[ "$out" = "hello" ] || { echo "FAIL read_file pipe"; exit 1; }
out=$(head -c 200000 /dev/zero | tr '\0' x | $TMPD/ache-rfpipe | wc -c) || { echo "FAIL read_file big pipe (rc=$?)"; exit 1; }
[ "$out" = "200001" ] || { echo "FAIL read_file big pipe"; exit 1; }
printf 'fn main() { print(len(read_file("/proc/version")) > 0) }\n' > $TMPD/ache-rfproc.ache
./seed/ache emit-c $TMPD/ache-rfproc.ache > $TMPD/ache-rfproc.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-rfproc $TMPD/ache-rfproc.c
out=$($TMPD/ache-rfproc) || { echo "FAIL read_file /proc (rc=$?)"; exit 1; }
[ "$out" = "1" ] || { echo "FAIL read_file /proc"; exit 1; }
printf 'fn main() { print(len(read_file("/tmp"))) }\n' > $TMPD/ache-rfdir.ache
./seed/ache emit-c $TMPD/ache-rfdir.ache > $TMPD/ache-rfdir.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-rfdir $TMPD/ache-rfdir.c
expect_fail 2 "read_file directory" $TMPD/ache-rfdir 2>/dev/null
# IO failures exit 2 everywhere: a generated program trapping in
# read_file/list_dir/read_line/read_stdin, the seed CLI, and the
# self-hosted tools (which read their input through read_file)
# must agree, or scripts cannot tell a missing file from a
# source error. NUL input stays 1: that is bad content, not IO.
printf 'fn main() { print(read_file("%s/ache-no-such-file-xyz")) }\n' "$TMPD" > $TMPD/ache-rfmiss.ache
./seed/ache emit-c $TMPD/ache-rfmiss.ache > $TMPD/ache-rfmiss.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-rfmiss $TMPD/ache-rfmiss.c
expect_fail 2 "read_file missing" $TMPD/ache-rfmiss 2>/dev/null
expect_fail 2 "seed lex missing" ./seed/ache lex $TMPD/ache-no-such-file-xyz 2>/dev/null
expect_fail 2 "self-hosted lex missing" $TMPD/ache-lex $TMPD/ache-no-such-file-xyz 2>/dev/null
printf 'fn main() { print(1) }\n' | ./seed/ache check /dev/stdin > /dev/null || { echo "FAIL seed check pipe"; exit 1; }
expect_fail 2 "seed check directory" ./seed/ache check /tmp 2>/dev/null
# leading-zero literals are decimal, unused params compile, print is void
printf 'fn f(a: int) -> int { return 010 } fn main() { print(f(2)) }\n' > $TMPD/ache-octal.ache
./seed/ache emit-c $TMPD/ache-octal.ache > $TMPD/ache-octal.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-octal $TMPD/ache-octal.c
out=$($TMPD/ache-octal) || { echo "FAIL leading zero literal (rc=$?)"; exit 1; }
[ "$out" = "10" ] || { echo "FAIL leading zero literal"; exit 1; }
printf 'fn main() { let x = print(1) print(x) }\n' > $TMPD/ache-printvoid.ache
expect_fail 1 "print bound as value" ./seed/ache check $TMPD/ache-printvoid.ache 2>/dev/null
# returning a void call is a statement; bare/void return in main exits 0
printf 'fn f() { return print(1) } fn main() { f() return print(2) }\n' > $TMPD/ache-retvoid.ache
./seed/ache emit-c $TMPD/ache-retvoid.ache > $TMPD/ache-retvoid.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-retvoid $TMPD/ache-retvoid.c
out=$($TMPD/ache-retvoid) || { echo "FAIL return void call (rc=$?)"; exit 1; }
[ "$out" = "1
2" ] || { echo "FAIL return void call"; exit 1; }
printf 'fn main() { print(1) return }\n' > $TMPD/ache-retbare.ache
./seed/ache emit-c $TMPD/ache-retbare.ache > $TMPD/ache-retbare.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-retbare $TMPD/ache-retbare.c
$TMPD/ache-retbare > /dev/null || { echo "FAIL bare return in main"; exit 1; }
# field type comes from the owner struct, not the first same-named field;
# a local may shadow an enum name
printf 'struct Other { v: int } struct Inner { v: string } struct Outer { inner: Inner } fn f() -> Inner { return Inner("s") } fn main() { let o = Outer(Inner("t")) print(o.inner.v) print(f().v) }\n' > $TMPD/ache-fieldowner.ache
./seed/ache emit-c $TMPD/ache-fieldowner.ache > $TMPD/ache-fieldowner.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-fieldowner $TMPD/ache-fieldowner.c
out=$($TMPD/ache-fieldowner) || { echo "FAIL field owner type (rc=$?)"; exit 1; }
[ "$out" = "t
s" ] || { echo "FAIL field owner type"; exit 1; }
printf 'struct Q { x: int } struct P { x: string } fn f() -> P { return P("s") } fn g(v: int) -> int { return v } fn main() { print(g(f().x)) }\n' > $TMPD/ache-fieldowner-neg.ache
check_diff $TMPD/ache-fieldowner-neg.ache
printf 'struct P { x: int } enum E { A, B } fn main() { let E = P(7) print(E.x) }\n' > $TMPD/ache-enumshadow.ache
./seed/ache emit-c $TMPD/ache-enumshadow.ache > $TMPD/ache-enumshadow.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-enumshadow $TMPD/ache-enumshadow.c
out=$($TMPD/ache-enumshadow) || { echo "FAIL enum name shadowed by local (rc=$?)"; exit 1; }
[ "$out" = "7" ] || { echo "FAIL enum name shadowed by local"; exit 1; }
# a variable may share its type's name; generated C must still compile
printf 'enum E { A, B } fn f(E: E) -> int { return match E { E.A => 1, E.B => 2 } } fn main() { let E = E.B print(f(E)) print(match E { E.A => 10, E.B => 20 }) }\n' > $TMPD/ache-typename.ache
./seed/ache emit-c $TMPD/ache-typename.ache > $TMPD/ache-typename.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-typename $TMPD/ache-typename.c
out=$($TMPD/ache-typename) || { echo "FAIL variable named as its type (rc=$?)"; exit 1; }
[ "$out" = "2
20" ] || { echo "FAIL variable named as its type"; exit 1; }
printf 'enum E { A, B } fn main() { for E in 0..match E.B { E.A => 1, E.B => 2 } { print(E) } }\n' > $TMPD/ache-forshadow.ache
./seed/ache emit-c $TMPD/ache-forshadow.ache > $TMPD/ache-forshadow.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-forshadow $TMPD/ache-forshadow.c
out=$($TMPD/ache-forshadow) || { echo "FAIL loop variable shadows enum in bound (rc=$?)"; exit 1; }
[ "$out" = "0
1" ] || { echo "FAIL loop variable shadows enum in bound"; exit 1; }
# emitter written in Ache: output must match the seed emit-c byte for
# byte (stdout, stderr and exit code) on every fixture below
./seed/ache emit-c compiler/emit.ache > $TMPD/ache-emit.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-emit $TMPD/ache-emit.c
emit_diff() {
    se=0; $TO ./seed/ache emit-c "$1" > $TMPD/ache-seed.c 2> $TMPD/ache-seed.err || se=$?
    ee=0; $TO $TMPD/ache-emit "$1" > $TMPD/ache-self.c 2> $TMPD/ache-self.err || ee=$?
    if [ $se -ne $ee ]; then echo "FAIL emit exit differs: $1"; exit 1; fi
    # Equal is not enough: both sides crashing, hanging or missing
    # identically must not pass. Fixtures exist, so 2 (usage/IO) is
    # a harness error here too; only 0 (accept) and 1 (reject) pass.
    [ $se -le 1 ] || { echo "FAIL emit exit not clean: $1 (rc=$se)"; exit 1; }
    diff $TMPD/ache-seed.c $TMPD/ache-self.c
    diff $TMPD/ache-seed.err $TMPD/ache-self.err
}
printf 'fn add(a: int, b: int) -> int { return a + b }\nfn greet(name: string) -> string { return "hi " + name }\nfn ratio(x: float) -> float { return x / 2.0 }\nfn neg(b: bool) -> bool { return !b }\nfn main() { print(add(1_000, 010)) print(greet("ache")) print(ratio(3.0)) print(neg(true)) print("a" == "a") print("a" != "b") print(7 %% 3) print(1 << 4) print(256 >> 2) print(-5) print(len("hello")) eprint(true) eprint(1.5) print(str(42) + chr(33)) }\n' > $TMPD/ache-emit1.ache
emit_diff $TMPD/ache-emit1.ache
printf 'fn f() { return print(1) } fn main() { f() return print(2) }\n' > $TMPD/ache-emit2.ache
emit_diff $TMPD/ache-emit2.ache
for f in examples/*.ache examples/vision/hello.ache compiler/*.ache; do emit_diff "$f"; done
emit_diff $TMPD/ache-cyclic.ache
emit_diff $TMPD/ache-neg50.ache
emit_diff $TMPD/ache-shadowcoll1.ache
emit_diff $TMPD/ache-shadowcoll2.ache
emit_diff $TMPD/ache-shadowcoll3.ache
printf 'fn main() { let mut xs = [1] match 1 { 1 => push(xs, 42), _ => push(xs, 0) } print(xs[0]) }\n' > $TMPD/ache-voidarm.ache
check_diff $TMPD/ache-voidarm.ache
emit_diff $TMPD/ache-voidarm.ache
emit_diff $TMPD/ache-boolmatch.ache
emit_diff $TMPD/ache-badcallee.ache
emit_diff $TMPD/ache-lambda.ache
emit_diff $TMPD/ache-exprstmt.ache
emit_diff $TMPD/ache-exprtrap.ache
check_diff $TMPD/ache-badesc.ache
emit_diff $TMPD/ache-badesc.ache
emit_diff $TMPD/ache-escapes.ache
# stage 2: the Ache-written emitter, compiled from its own output,
# emits byte-identical C for itself again
$TMPD/ache-emit compiler/emit.ache > $TMPD/ache-stage2.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-emit2 $TMPD/ache-stage2.c
$TMPD/ache-emit2 compiler/emit.ache > $TMPD/ache-stage3.c
diff $TMPD/ache-stage2.c $TMPD/ache-stage3.c
# a long call chain from a global initializer is not deep nesting
{ i=0; while [ $i -lt 199 ]; do echo "fn f$i() -> int { return f$((i+1))() }"; i=$((i+1)); done
  echo 'fn f199() -> int { return 42 }'; echo 'let a = f0()'; echo 'fn main() { print(a) }'; } > $TMPD/ache-chain.ache
check_diff $TMPD/ache-chain.ache
emit_diff $TMPD/ache-chain.ache
# the initializer walk stacks scopes per call frame: a callee's locals
# must not overwrite the caller's, or a parameter shadowing a later
# global is forgotten (false error) and a callee local named like a
# later global hides a real use-before-initialization (missed error)
printf 'fn f() -> int { let q = 2 return q }\nfn g(later: int) -> int { let t = f() return later + t }\nlet a = g(5)\nlet later = 10\nfn main() { print(a) }\n' > $TMPD/ache-initframe1.ache
./seed/ache check $TMPD/ache-initframe1.ache > /dev/null || { echo "FAIL init frame shadow"; exit 1; }
check_diff $TMPD/ache-initframe1.ache
emit_diff $TMPD/ache-initframe1.ache
printf 'fn f() -> int { let later = 2 return later }\nfn g(p: int) -> int { let t = f() return later + t + p }\nlet a = g(1)\nlet later = 10\nfn main() { print(a) }\n' > $TMPD/ache-initframe2.ache
expect_fail 1 "init frame hides uninitialized global" ./seed/ache check $TMPD/ache-initframe2.ache 2>/dev/null
check_diff $TMPD/ache-initframe2.ache
emit_diff $TMPD/ache-initframe2.ache
# a lambda reachable from a global initializer is rejected as
# unsupported, not misreported by the initializer walk: its
# parameter shadowing a later global is a binder, not a use
# before initialization
printf 'fn g() -> int { let f = |later| later + 1 return f(5) }\nlet a = g()\nlet later = 10\nfn main() { print(a) }\n' > $TMPD/ache-initlambda.ache
rc=0; ./seed/ache check $TMPD/ache-initlambda.ache 2> $TMPD/ache-initlambda.err || rc=$?
[ $rc -eq 1 ] && grep -q "lambda not supported yet" $TMPD/ache-initlambda.err || { echo "FAIL init lambda diagnostic rc=$rc"; cat $TMPD/ache-initlambda.err; exit 1; }
check_diff $TMPD/ache-initlambda.ache
emit_diff $TMPD/ache-initlambda.ache
# pack must not write a module the reader calls corrupt: a left-deep
# chain in the window past the reader's AST depth limit (but under
# the checker's) is refused, and an existing output is left alone
{ printf 'fn main() { print(1'; i=1; while [ $i -lt 510 ]; do printf '+1'; i=$((i+1)); done; printf ') }\n'; } > $TMPD/ache-packdeep.ache
printf 'sentinel\n' > $TMPD/ache-packdeep.acheb
expect_fail 1 "pack wrote a too-deep module" ./seed/ache pack $TMPD/ache-packdeep.ache $TMPD/ache-packdeep.acheb 2>/dev/null
out=$(cat $TMPD/ache-packdeep.acheb) || { echo "FAIL pack clobbered output on refusal (rc=$?)"; exit 1; }
[ "$out" = "sentinel" ] || { echo "FAIL pack clobbered output on refusal"; exit 1; }
# typedefs emit in dependency order, in the repeated-scan order: a
# type whose dependency is declared after it waits a round, so B and
# C (independent) precede A even though A is declared first. A long
# reverse dependency chain must stay near-linear, not cubic.
printf 'struct A { x: C }\nstruct B { x: int }\nstruct C { x: int }\nfn main() { print(1) }\n' > $TMPD/ache-typedef-order.ache
emit_diff $TMPD/ache-typedef-order.ache
{ i=0; while [ $i -lt 399 ]; do echo "struct S$i { x: S$((i+1)) }"; i=$((i+1)); done
  echo 'struct S399 { x: int }'; echo 'fn main() { print(1) }'; } > $TMPD/ache-revtypes.ache
emit_diff $TMPD/ache-revtypes.ache
printf 'struct A { x: B }\nstruct B { x: A }\nfn main() { print(1) }\n' > $TMPD/ache-cyclic2.ache
emit_diff $TMPD/ache-cyclic2.ache
# range bounds evaluate left to right: the lower bound is read before
# the upper bound's side effects run
printf 'let mut x = 0\nfn hi() -> int { x = 5 return 3 }\nfn main() { for i in x..hi() { print(i) } print(x) }\n' > $TMPD/ache-rangeorder.ache
./seed/ache emit-c $TMPD/ache-rangeorder.ache > $TMPD/ache-rangeorder.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-rangeorder $TMPD/ache-rangeorder.c
out=$($TMPD/ache-rangeorder) || { echo "FAIL range bound order (rc=$?)"; exit 1; }
[ "$out" = "0
1
2
5" ] || { echo "FAIL range bound order"; exit 1; }
emit_diff $TMPD/ache-rangeorder.ache
# push/map_set mutate through their first argument: a temporary target
# would silently discard the mutation, so it is an error
printf 'fn main() { push([1, 2], 3) }\n' > $TMPD/ache-pushtemp.ache
expect_fail 1 "push to temporary accepted" ./seed/ache check $TMPD/ache-pushtemp.ache 2>/dev/null
check_diff $TMPD/ache-pushtemp.ache
emit_diff $TMPD/ache-pushtemp.ache
printf 'fn main() { push(split("a,b", ","), "c") }\n' > $TMPD/ache-pushsplit.ache
expect_fail 1 "push to call result accepted" ./seed/ache check $TMPD/ache-pushsplit.ache 2>/dev/null
check_diff $TMPD/ache-pushsplit.ache
emit_diff $TMPD/ache-pushsplit.ache
printf 'fn main() { map_set(map_new(), "k", 1) }\n' > $TMPD/ache-mapsettemp.ache
expect_fail 1 "map_set on temporary accepted" ./seed/ache check $TMPD/ache-mapsettemp.ache 2>/dev/null
check_diff $TMPD/ache-mapsettemp.ache
emit_diff $TMPD/ache-mapsettemp.ache
# ? and ?. parse (so the tokens keep their meaning reserved) but
# Option/Result are not in yet: check rejects them with a directed
# message instead of passing and dying in codegen
printf 'fn f() -> int { return 1 }\nfn main() { print(f()?) }\n' > $TMPD/ache-tryop.ache
expect_fail 1 "? accepted by check" ./seed/ache check $TMPD/ache-tryop.ache 2>/dev/null
check_diff $TMPD/ache-tryop.ache
emit_diff $TMPD/ache-tryop.ache
printf 'struct P { x: int }\nfn main() { let p = P(1) print(p?.x) }\n' > $TMPD/ache-optchain.ache
./seed/ache parse $TMPD/ache-optchain.ache > $TMPD/ache-seed.ast
$TMPD/ache-parse $TMPD/ache-optchain.ache > $TMPD/ache-self.ast
diff $TMPD/ache-seed.ast $TMPD/ache-self.ast
grep -qF '(try ?.' $TMPD/ache-seed.ast || { echo "FAIL ?. not kept on try node"; exit 1; }
expect_fail 1 "?. accepted by check" ./seed/ache check $TMPD/ache-optchain.ache 2>/dev/null
check_diff $TMPD/ache-optchain.ache
emit_diff $TMPD/ache-optchain.ache
# compound assignment evaluates its target exactly once, before the
# right side: the index function runs once and the element it named
# is the element updated
printf 'let mut n = 0\nfn idx() -> int { n = n + 1 return n }\nfn main() { let mut xs = [10, 20, 30] xs[idx()] += 100 print(xs[0]) print(xs[1]) print(xs[2]) print(n) }\n' > $TMPD/ache-cmpidx.ache
./seed/ache emit-c $TMPD/ache-cmpidx.ache > $TMPD/ache-cmpidx.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-cmpidx $TMPD/ache-cmpidx.c
out=$($TMPD/ache-cmpidx) || { echo "FAIL compound index assignment (rc=$?)"; exit 1; }
[ "$out" = "10
120
30
1" ] || { echo "FAIL compound index assignment"; exit 1; }
emit_diff $TMPD/ache-cmpidx.ache
# the target is read before the right side runs, for fields too
printf 'struct G { s: int, f: float, t: string }\nlet mut g = G(10, 1.5, "a")\nfn bump() -> int { g.s = 99 return 1 }\nfn main() { g.s += bump() print(g.s) g.f += 2.5 print(g.f) g.t += "b" print(g.t) let mut ss = ["x", "y"] ss[1] += "z" print(ss[1]) }\n' > $TMPD/ache-cmpfield.ache
./seed/ache emit-c $TMPD/ache-cmpfield.ache > $TMPD/ache-cmpfield.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-cmpfield $TMPD/ache-cmpfield.c
out=$($TMPD/ache-cmpfield) || { echo "FAIL compound field assignment (rc=$?)"; exit 1; }
[ "$out" = "11
4
ab
yz" ] || { echo "FAIL compound field assignment"; exit 1; }
emit_diff $TMPD/ache-cmpfield.ache
# an indexed compound target is also read before the right side runs,
# even when the right side rewrites that same element
printf 'let mut xs = [10, 20]\nlet mut ss = ["a", "b"]\nfn bump() -> int { xs[0] = 99 return 1 }\nfn bumps() -> string { ss[0] = "z" return "b" }\nfn main() { xs[0] += bump() print(xs[0]) ss[0] += bumps() print(ss[0]) }\n' > $TMPD/ache-cmpread.ache
./seed/ache emit-c $TMPD/ache-cmpread.ache > $TMPD/ache-cmpread.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-cmpread $TMPD/ache-cmpread.c
out=$($TMPD/ache-cmpread) || { echo "FAIL compound index read order (rc=$?)"; exit 1; }
[ "$out" = "11
ab" ] || { echo "FAIL compound index read order"; exit 1; }
emit_diff $TMPD/ache-cmpread.ache
# %= completes the arithmetic compound assignments: int-only like
# binary %, same ache_mod trap, target read before the right side
printf 'struct G { s: int }\nlet mut g = G(29)\nlet mut n = 0\nfn idx() -> int { n = n + 1 return n }\nfn main() { let mut x = 17 x %%= 5 print(x) print(x %%= 1) let mut y = 0 - 17 y %%= 5 print(y) g.s %%= 7 print(g.s) let mut xs = [10, 23, 30] xs[idx()] %%= 6 print(xs[0]) print(xs[1]) print(xs[2]) print(n) let mut m = 0 - 9223372036854775807 - 1 m %%= 0 - 1 print(m) }\n' > $TMPD/ache-cmpmod.ache
./seed/ache emit-c $TMPD/ache-cmpmod.ache > $TMPD/ache-cmpmod.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-cmpmod $TMPD/ache-cmpmod.c
out=$($TMPD/ache-cmpmod) || { echo "FAIL compound modulo assignment (rc=$?)"; exit 1; }
[ "$out" = "2
0
-2
1
10
5
30
1
0" ] || { echo "FAIL compound modulo assignment"; exit 1; }
check_diff $TMPD/ache-cmpmod.ache
emit_diff $TMPD/ache-cmpmod.ache
printf 'fn main() { let mut x = 5 x %%= 0 print(x) }\n' > $TMPD/ache-cmpmod0.ache
./seed/ache emit-c $TMPD/ache-cmpmod0.ache > $TMPD/ache-cmpmod0.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-cmpmod0 $TMPD/ache-cmpmod0.c
rc=0; $TMPD/ache-cmpmod0 > $TMPD/ache-cmpmod0.out 2> $TMPD/ache-cmpmod0.err || rc=$?
[ $rc -eq 1 ] && [ ! -s $TMPD/ache-cmpmod0.out ] && grep -q "division by zero" $TMPD/ache-cmpmod0.err || { echo "FAIL compound modulo zero trap rc=$rc"; exit 1; }
printf 'fn main() { let mut f = 5.5 f %%= 2.0 print(f) }\n' > $TMPD/ache-cmpmodfloat.ache
rc=0; ./seed/ache check $TMPD/ache-cmpmodfloat.ache 2> $TMPD/ache-cmpmodfloat.err || rc=$?
[ $rc -eq 1 ] && grep -qF "operator needs int operands: '%='" $TMPD/ache-cmpmodfloat.err || { echo "FAIL float compound modulo rc=$rc"; exit 1; }
check_diff $TMPD/ache-cmpmodfloat.ache
emit_diff $TMPD/ache-cmpmodfloat.ache
printf 'fn main() { let mut s = "a" s %%= "b" }\n' > $TMPD/ache-cmpmodstr.ache
check_diff $TMPD/ache-cmpmodstr.ache
emit_diff $TMPD/ache-cmpmodstr.ache
# an assignment expression has the type of its target, not always int
printf 'enum E { A(string), B }\nfn main() { let mut s = "a" print(s = "b") print(s += "c") let mut f = 1.5 print(f = 2.5) let mut b = true print(b = false) let mut xs = [1, 2] print(xs[1] += 10) let e = E.A(s = "z") print(match e { E.A(v) => v, E.B => "x" }) }\n' > $TMPD/ache-assigntype.ache
./seed/ache emit-c $TMPD/ache-assigntype.ache > $TMPD/ache-assigntype.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-assigntype $TMPD/ache-assigntype.c
out=$($TMPD/ache-assigntype) || { echo "FAIL assignment expression type (rc=$?)"; exit 1; }
[ "$out" = "b
bc
2.5
0
12
z" ] || { echo "FAIL assignment expression type"; exit 1; }
check_diff $TMPD/ache-assigntype.ache
emit_diff $TMPD/ache-assigntype.ache
# plain indexed assignment is an expression too: it yields the stored
# value (int and string), it is not a void statement
printf 'fn main() { let mut xs = [1, 2] print(xs[0] = 9) print((xs[1] = 8) + 1) let mut ss = ["a"] print(ss[0] = "z") print((ss[0] = "y") + "!") print(xs[0]) print(ss[0]) }\n' > $TMPD/ache-assignidx.ache
./seed/ache emit-c $TMPD/ache-assignidx.ache > $TMPD/ache-assignidx.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-assignidx $TMPD/ache-assignidx.c
out=$($TMPD/ache-assignidx) || { echo "FAIL indexed assignment expression value (rc=$?)"; exit 1; }
[ "$out" = "9
9
z
y!
9
y" ] || { echo "FAIL indexed assignment expression value"; exit 1; }
check_diff $TMPD/ache-assignidx.ache
emit_diff $TMPD/ache-assignidx.ache
printf 'enum E { A, B } fn main() { let mut e = E.A print(e = E.B) }\n' > $TMPD/ache-assignenum.ache
expect_fail 1 "print enum assignment accepted" ./seed/ache check $TMPD/ache-assignenum.ache 2>/dev/null
check_diff $TMPD/ache-assignenum.ache
# negative literal patterns work, and duplicate arms are caught by
# value, not spelling: 01 is 1, 1_0 is 10, -0 is 0, 1.50 is 1.5
printf 'fn main() { let x = 0 - 2 print(match x { -2 => "neg2", -1 => "neg1", 0 => "zero", _ => "other" }) let f = 0.0 - 1.5 print(match f { -1.5 => "negf", 1.5 => "posf", _ => "other" }) print(match 3 { 01 => "a", 2 => "b", _ => "c" }) }\n' > $TMPD/ache-negpat.ache
./seed/ache emit-c $TMPD/ache-negpat.ache > $TMPD/ache-negpat.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-negpat $TMPD/ache-negpat.c
out=$($TMPD/ache-negpat) || { echo "FAIL negative match pattern (rc=$?)"; exit 1; }
[ "$out" = "neg2
negf
c" ] || { echo "FAIL negative match pattern"; exit 1; }
./seed/ache parse $TMPD/ache-negpat.ache > $TMPD/ache-seed.ast
$TMPD/ache-parse $TMPD/ache-negpat.ache > $TMPD/ache-self.ast
diff $TMPD/ache-seed.ast $TMPD/ache-self.ast
check_diff $TMPD/ache-negpat.ache
emit_diff $TMPD/ache-negpat.ache
for dup in 'match 1 { 01 => "a", 1 => "b", _ => "c" }' \
           'match 10 { 1_0 => "a", 10 => "b", _ => "c" }' \
           'match 0 { -0 => "a", 0 => "b", _ => "c" }' \
           'match 1.5 { 1.50 => "a", 1.5 => "b", _ => "c" }' \
           'match 0 - 1 { -1 => "a", -01 => "b", _ => "c" }'; do
    printf 'fn main() { print(%s) }\n' "$dup" > $TMPD/ache-duppat.ache
    expect_fail 1 "duplicate pattern accepted: $dup" ./seed/ache check $TMPD/ache-duppat.ache 2>/dev/null
    check_diff $TMPD/ache-duppat.ache
    emit_diff $TMPD/ache-duppat.ache
done
# duplicate-arm checking is a hash set, not a scan of previous arms:
# 8000 arms check in milliseconds, and a duplicate at the very end
# is still caught, seed and Ache alike
awk 'BEGIN { printf "fn main() { print(match 1 { "; for (i = 0; i < 8000; i++) printf "%d => %d, ", i, i; printf "_ => 0 }) }\n" }' > $TMPD/ache-bigmatch.ache
check_diff $TMPD/ache-bigmatch.ache
awk 'BEGIN { printf "fn main() { print(match 1 { "; for (i = 0; i < 8000; i++) printf "%d => %d, ", i, i; printf "42 => 0, _ => 0 }) }\n" }' > $TMPD/ache-bigmatchdup.ache
check_diff $TMPD/ache-bigmatchdup.ache
emit_diff $TMPD/ache-bigmatchdup.ache
# trim builtin: strips space, tab, newline and carriage return
printf 'fn main() { print("[" + trim("  hi there \\t\\n") + "]") print("[" + trim("\\r\\n\\t ") + "]") print("[" + trim("x") + "]") print(len(trim("  a b  "))) }\n' > $TMPD/ache-trim.ache
./seed/ache emit-c $TMPD/ache-trim.ache > $TMPD/ache-trim.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-trim $TMPD/ache-trim.c
out=$($TMPD/ache-trim) || { echo "FAIL trim builtin (rc=$?)"; exit 1; }
[ "$out" = "[hi there]
[]
[x]
3" ] || { echo "FAIL trim builtin"; exit 1; }
check_diff $TMPD/ache-trim.ache
emit_diff $TMPD/ache-trim.ache
printf 'fn main() { print(trim(1)) }\n' > $TMPD/ache-trimty.ache
expect_fail 1 "trim(int) accepted" ./seed/ache check $TMPD/ache-trimty.ache 2>/dev/null
check_diff $TMPD/ache-trimty.ache
printf 'fn main() { print(trim("a", "b")) }\n' > $TMPD/ache-trimarity.ache
expect_fail 1 "trim arity accepted" ./seed/ache check $TMPD/ache-trimarity.ache 2>/dev/null
check_diff $TMPD/ache-trimarity.ache
# deep nesting is a clean error in every recursive construct, never a
# crash: call arguments, array literals, index, match, lambda,
# assignment chains, else-if chains and blocks all count against the
# same budget, in the seed and the Ache-written front ends alike
deep_reject() {
    rc=0; ./seed/ache parse "$1" > $TMPD/ache-deep.out 2> $TMPD/ache-deep.err || rc=$?
    [ $rc -eq 1 ] || { echo "FAIL deep parse rc=$rc: $1"; exit 1; }
    [ ! -s $TMPD/ache-deep.out ] || { echo "FAIL deep parse wrote output: $1"; exit 1; }
    grep -q "nesting too deep" $TMPD/ache-deep.err || { echo "FAIL deep parse message: $1"; exit 1; }
    rc=0; $TMPD/ache-parse "$1" > $TMPD/ache-deep.out 2> $TMPD/ache-deep.err || rc=$?
    [ $rc -eq 1 ] || { echo "FAIL deep ache-parse rc=$rc: $1"; exit 1; }
    [ ! -s $TMPD/ache-deep.out ] || { echo "FAIL deep ache-parse wrote output: $1"; exit 1; }
    check_diff "$1"
    emit_diff "$1"
}
{ printf 'fn f(x: int) -> int { return x }\nfn main() { print('
  i=0; while [ $i -lt 300 ]; do printf 'f('; i=$((i+1)); done; printf '1'
  i=0; while [ $i -lt 300 ]; do printf ')'; i=$((i+1)); done; printf ') }\n'; } > $TMPD/ache-deepcall.ache
{ printf 'fn main() { let x = '
  i=0; while [ $i -lt 300 ]; do printf '['; i=$((i+1)); done; printf '1'
  i=0; while [ $i -lt 300 ]; do printf ']'; i=$((i+1)); done; printf ' print(1) }\n'; } > $TMPD/ache-deeparray.ache
{ printf 'fn main() { let mut xs = [1] print('
  i=0; while [ $i -lt 300 ]; do printf 'xs['; i=$((i+1)); done; printf '0'
  i=0; while [ $i -lt 300 ]; do printf ']'; i=$((i+1)); done; printf ') }\n'; } > $TMPD/ache-deepindex.ache
{ printf 'fn main() { print('
  i=0; while [ $i -lt 300 ]; do printf 'match 1 { _ => '; i=$((i+1)); done; printf '1'
  i=0; while [ $i -lt 300 ]; do printf ' }'; i=$((i+1)); done; printf ') }\n'; } > $TMPD/ache-deepmatch.ache
{ printf 'fn main() { let f = '
  i=0; while [ $i -lt 300 ]; do printf '|x| '; i=$((i+1)); done; printf 'x print(1) }\n'; } > $TMPD/ache-deeplambda.ache
{ printf 'fn main() { let mut a = 0 '
  i=0; while [ $i -lt 300 ]; do printf 'a = '; i=$((i+1)); done; printf '1 print(a) }\n'; } > $TMPD/ache-deepassign.ache
{ printf 'fn main() { '
  i=0; while [ $i -lt 300 ]; do printf 'if false { print(0) } else '; i=$((i+1)); done
  printf '{ print(1) } }\n'; } > $TMPD/ache-deepelseif.ache
{ printf 'fn main() { '
  i=0; while [ $i -lt 300 ]; do printf 'if true { '; i=$((i+1)); done; printf 'print(1)'
  i=0; while [ $i -lt 300 ]; do printf ' }'; i=$((i+1)); done; printf ' }\n'; } > $TMPD/ache-deepblock.ache
{ printf 'struct P { x: int }\nfn main() { let p = P(1) print(p'
  i=0; while [ $i -lt 600 ]; do printf '.x'; i=$((i+1)); done; printf ') }\n'; } > $TMPD/ache-deepfield.ache
{ printf 'fn main() { print(1'
  i=0; while [ $i -lt 600 ]; do printf '+1'; i=$((i+1)); done; printf ') }\n'; } > $TMPD/ache-deepbin.ache
{ printf 'fn main() { print(1'
  i=0; while [ $i -lt 600 ]; do printf '?'; i=$((i+1)); done; printf ') }\n'; } > $TMPD/ache-deeptry.ache
for f in $TMPD/ache-deepcall.ache $TMPD/ache-deeparray.ache \
         $TMPD/ache-deepfield.ache $TMPD/ache-deepbin.ache $TMPD/ache-deeptry.ache \
         $TMPD/ache-deepindex.ache $TMPD/ache-deepmatch.ache \
         $TMPD/ache-deeplambda.ache $TMPD/ache-deepassign.ache \
         $TMPD/ache-deepelseif.ache $TMPD/ache-deepblock.ache; do
    deep_reject "$f"
done
# a left-deep chain in a global initializer is parsed iteratively,
# so it reaches check with a very deep tree: registration must not
# infer() it before check_expr's depth guard runs (that overflowed
# the C stack at ~150k terms). Clean rejection, seed and self alike.
{ printf 'let g = 1'; awk 'BEGIN { for (i = 0; i < 200000; i++) printf "+1" }'
  printf '\nfn main() { print(g) }\n'; } > $TMPD/ache-deepglobal.ache
check_diff $TMPD/ache-deepglobal.ache
emit_diff $TMPD/ache-deepglobal.ache
rc=0; ./seed/ache check $TMPD/ache-deepglobal.ache > /dev/null 2> $TMPD/ache-deepglobal.err || rc=$?
[ $rc -eq 1 ] && grep -q "nesting" $TMPD/ache-deepglobal.err || { echo "FAIL deepglobal rc=$rc"; exit 1; }
# many shallow calls in sequence do not accumulate nesting
{ echo 'fn f(x: int) -> int { return x }'; echo 'fn main() {'
  i=0; while [ $i -lt 300 ]; do echo '    print(f(1))'; i=$((i+1)); done; echo '}'; } > $TMPD/ache-shallowcalls.ache
./seed/ache check $TMPD/ache-shallowcalls.ache > /dev/null
check_diff $TMPD/ache-shallowcalls.ache
# CLI validation comes before any file access: an unknown command is
# reported as such even when the named file would not lex, a known
# command with the wrong arity is a usage error, and IO failures are
# exit 2 for every command including info/dump
rc=0; ./seed/ache bogus $TMPD/ache-badesc.ache > /dev/null 2> $TMPD/ache-cli.err || rc=$?
[ $rc -eq 2 ] || { echo "FAIL unknown command rc=$rc"; exit 1; }
grep -q "unknown command bogus" $TMPD/ache-cli.err || { echo "FAIL unknown command message"; exit 1; }
if grep -q "invalid escape" $TMPD/ache-cli.err; then echo "FAIL unknown command lexed file first"; exit 1; fi
rc=0; ./seed/ache pack examples/fib.ache > /dev/null 2> $TMPD/ache-cli.err || rc=$?
[ $rc -eq 2 ] || { echo "FAIL pack arity rc=$rc"; exit 1; }
grep -q "^usage:" $TMPD/ache-cli.err || { echo "FAIL pack arity message"; exit 1; }
rc=0; ./seed/ache check examples/fib.ache extra > /dev/null 2>&1 || rc=$?
[ $rc -eq 2 ] || { echo "FAIL extra argument rc=$rc"; exit 1; }
# the self-hosted tools reject extra arguments the same way,
# instead of silently ignoring everything past the file
for tool in $TMPD/ache-lex $TMPD/ache-parse $TMPD/ache-check $TMPD/ache-emit; do
    rc=0; $tool examples/fib.ache extra > /dev/null 2> $TMPD/ache-cli.err || rc=$?
    [ $rc -eq 2 ] || { echo "FAIL $tool extra argument rc=$rc"; exit 1; }
    grep -q "^usage:" $TMPD/ache-cli.err || { echo "FAIL $tool extra argument message"; exit 1; }
    rc=0; $tool > /dev/null 2> $TMPD/ache-cli.err || rc=$?
    [ $rc -eq 2 ] || { echo "FAIL $tool no argument rc=$rc"; exit 1; }
    grep -q "^usage:" $TMPD/ache-cli.err || { echo "FAIL $tool no argument message"; exit 1; }
done
for cmd in lex parse check emit-c info dump; do
    rc=0; ./seed/ache $cmd $TMPD/ache-no-such-file > /dev/null 2>&1 || rc=$?
    [ $rc -eq 2 ] || { echo "FAIL $cmd missing file rc=$rc"; exit 1; }
done
rc=0; ./seed/ache pack examples/fib.ache $TMPD/ache-no-such-dir/out.acheb > /dev/null 2>&1 || rc=$?
[ $rc -eq 2 ] || { echo "FAIL pack unwritable output rc=$rc"; exit 1; }
./seed/ache --help > $TMPD/ache-cli.out 2> $TMPD/ache-cli.err || { echo "FAIL --help rc"; exit 1; }
grep -q "^usage:" $TMPD/ache-cli.out || { echo "FAIL --help output"; exit 1; }
[ ! -s $TMPD/ache-cli.err ] || { echo "FAIL --help wrote stderr"; exit 1; }
# --help/--version with extra arguments are usage errors, not
# "unknown command --help"; --version names the build on stdout
for flag in --help -h --version -V; do
    rc=0; ./seed/ache $flag extra > $TMPD/ache-cli.out 2> $TMPD/ache-cli.err || rc=$?
    [ $rc -eq 2 ] && [ ! -s $TMPD/ache-cli.out ] || { echo "FAIL $flag extra rc=$rc"; exit 1; }
    grep -q "^usage:" $TMPD/ache-cli.err || { echo "FAIL $flag extra message"; exit 1; }
    if grep -q "unknown command" $TMPD/ache-cli.err; then echo "FAIL $flag called unknown"; exit 1; fi
done
./seed/ache --version > $TMPD/ache-cli.out 2> $TMPD/ache-cli.err || { echo "FAIL --version rc"; exit 1; }
grep -Eq "^ache [0-9]+\.[0-9]+\.[0-9]+" $TMPD/ache-cli.out || { echo "FAIL --version output"; cat $TMPD/ache-cli.out; exit 1; }
[ ! -s $TMPD/ache-cli.err ] || { echo "FAIL --version wrote stderr"; exit 1; }
rc=0; ./seed/ache > /dev/null 2>&1 || rc=$?
[ $rc -eq 2 ] || { echo "FAIL no arguments rc=$rc"; exit 1; }
# pack refuses outputs that would destroy data: the input itself, a
# symlink, a directory; a pre-existing "<out>.tmp" file is not ours
# to truncate either
cp examples/fib.ache $TMPD/ache-packself.ache
expect_fail 2 "pack onto input accepted" ./seed/ache pack $TMPD/ache-packself.ache $TMPD/ache-packself.ache 2>/dev/null
diff examples/fib.ache $TMPD/ache-packself.ache
printf 'keep me\n' > $TMPD/ache-packtarget.txt
ln -sf $TMPD/ache-packtarget.txt $TMPD/ache-packlink.acheb
expect_fail 2 "pack onto symlink accepted" ./seed/ache pack examples/fib.ache $TMPD/ache-packlink.acheb 2>/dev/null
out=$(cat $TMPD/ache-packtarget.txt) || { echo "FAIL pack symlink target changed (rc=$?)"; exit 1; }
[ "$out" = "keep me" ] || { echo "FAIL pack symlink target changed"; exit 1; }
expect_fail 2 "pack onto directory accepted" ./seed/ache pack examples/fib.ache /tmp 2>/dev/null
printf 'not yours\n' > $TMPD/ache-packtmp.acheb.tmp
./seed/ache pack examples/fib.ache $TMPD/ache-packtmp.acheb > /dev/null
out=$(cat $TMPD/ache-packtmp.acheb.tmp) || { echo "FAIL pack clobbered .tmp file (rc=$?)"; exit 1; }
[ "$out" = "not yours" ] || { echo "FAIL pack clobbered .tmp file"; exit 1; }
./seed/ache info $TMPD/ache-packtmp.acheb > /dev/null
# replacing an existing output keeps its permissions, never widens them
chmod 600 $TMPD/ache-packtmp.acheb
./seed/ache pack examples/fib.ache $TMPD/ache-packtmp.acheb > /dev/null
out=$(stat -c %a $TMPD/ache-packtmp.acheb) || { echo "FAIL pack widened output permissions (rc=$?)"; exit 1; }
[ "$out" = "600" ] || { echo "FAIL pack widened output permissions"; exit 1; }
# map_keys builtin: every key once, sorted, so iteration is deterministic
printf 'fn main() { let mut counts = map_new() map_set(counts, "banana", 2) map_set(counts, "apple", 5) map_set(counts, "cherry", 1) map_set(counts, "apple", 7) print(join(map_keys(counts), ",")) for k in map_keys(counts) { print(k + "=" + str(map_get(counts, k))) } print(len(map_keys(map_new()))) }\n' > $TMPD/ache-mapkeys.ache
./seed/ache emit-c $TMPD/ache-mapkeys.ache > $TMPD/ache-mapkeys.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-mapkeys $TMPD/ache-mapkeys.c
out=$($TMPD/ache-mapkeys) || { echo "FAIL map_keys builtin (rc=$?)"; exit 1; }
[ "$out" = "apple,banana,cherry
apple=7
banana=2
cherry=1
0" ] || { echo "FAIL map_keys builtin"; exit 1; }
# the map hash is seeded per process, so precomputed colliding keys
# cannot force quadratic probing; observable behavior must not depend
# on the seed, and ACHE_HASH_SEED pins it for reproducibility
grep -q '/dev/urandom' $TMPD/ache-mapkeys.c || { echo "FAIL map hash seed missing"; exit 1; }
out=$(ACHE_HASH_SEED=1 $TMPD/ache-mapkeys) || { echo "FAIL map behavior depends on hash seed (rc=$?)"; exit 1; }
want=$(ACHE_HASH_SEED=999999 $TMPD/ache-mapkeys) || { echo "FAIL map behavior depends on hash seed (rc=$?)"; exit 1; }
[ "$out" = "$want" ] || { echo "FAIL map behavior depends on hash seed"; exit 1; }
out=$($TMPD/ache-mapkeys) || { echo "FAIL map behavior unstable across runs (rc=$?)"; exit 1; }
want=$($TMPD/ache-mapkeys) || { echo "FAIL map behavior unstable across runs (rc=$?)"; exit 1; }
[ "$out" = "$want" ] || { echo "FAIL map behavior unstable across runs"; exit 1; }
check_diff $TMPD/ache-mapkeys.ache
emit_diff $TMPD/ache-mapkeys.ache
printf 'fn main() { print(map_keys(1)) }\n' > $TMPD/ache-mapkeysty.ache
expect_fail 1 "map_keys(int) accepted" ./seed/ache check $TMPD/ache-mapkeysty.ache 2>/dev/null
check_diff $TMPD/ache-mapkeysty.ache
printf 'fn main() { let mut m = map_new() print(map_keys(m, m)) }\n' > $TMPD/ache-mapkeysarity.ache
expect_fail 1 "map_keys arity accepted" ./seed/ache check $TMPD/ache-mapkeysarity.ache 2>/dev/null
check_diff $TMPD/ache-mapkeysarity.ache
# map growth across many doublings, then updating every existing key:
# updates must not lose entries or grow the map, and the old tables
# are freed on grow (the sum pins the values, map_len pins the count)
printf 'fn main() { let mut m = map_new() for i in 0..5000 { map_set(m, "k" + str(i), i) } for i in 0..5000 { map_set(m, "k" + str(i), i * 2) } let mut sum = 0 for i in 0..5000 { sum = sum + map_get(m, "k" + str(i)) } print(sum) print(map_len(m)) }\n' > $TMPD/ache-mapgrow.ache
./seed/ache emit-c $TMPD/ache-mapgrow.ache > $TMPD/ache-mapgrow.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-mapgrow $TMPD/ache-mapgrow.c
out=$($TMPD/ache-mapgrow) || { echo "FAIL map grow/update (rc=$?)"; exit 1; }
[ "$out" = "24995000
5000" ] || { echo "FAIL map grow/update"; exit 1; }
emit_diff $TMPD/ache-mapgrow.ache
# match arms may return arrays and maps, not only scalars
printf 'fn main() { let x = 2 let ys = match x { 1 => [10, 20], _ => [30, 40, 50] } print(len(ys)) print(ys[2]) let ss = match x { 2 => ["a", "b"], _ => ["c"] } print(join(ss, "-")) let mut m = match x { 2 => map_new(), _ => map_new() } map_set(m, "k", 9) print(map_get(m, "k")) }\n' > $TMPD/ache-matcharr.ache
./seed/ache emit-c $TMPD/ache-matcharr.ache > $TMPD/ache-matcharr.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-matcharr $TMPD/ache-matcharr.c
out=$($TMPD/ache-matcharr) || { echo "FAIL match array/map result (rc=$?)"; exit 1; }
[ "$out" = "3
50
a-b
9" ] || { echo "FAIL match array/map result"; exit 1; }
check_diff $TMPD/ache-matcharr.ache
emit_diff $TMPD/ache-matcharr.ache
# join copies at an offset, never rescans the accumulated string
printf 'fn main() { let mut parts = split("", ",") for i in 0..1000 { push(parts, "ab") } let s = join(parts, "-") print(len(s)) print(slice(s, 0, 8)) print(slice(s, len(s) - 5, len(s))) print(join(split("", ","), "-") == "") }\n' > $TMPD/ache-join.ache
./seed/ache emit-c $TMPD/ache-join.ache > $TMPD/ache-join.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-join $TMPD/ache-join.c
out=$($TMPD/ache-join) || { echo "FAIL join builtin (rc=$?)"; exit 1; }
[ "$out" = "2999
ab-ab-ab
ab-ab
1" ] || { echo "FAIL join builtin"; exit 1; }
check_diff $TMPD/ache-join.ache
emit_diff $TMPD/ache-join.ache
# arguments, array elements and index operands evaluate left to
# right, never in the C compiler's order: a read before a side
# effect sees the old value, nested calls keep their order, and
# map_set stores the value under the key evaluated before it
printf 'struct P { x: int, y: int }\nlet mut n = 0\nlet mut x = 10\nlet mut xs = [10, 20]\nfn next() -> int { n = n + 1 return n }\nfn pair(a: int, b: int) -> int { return a * 10 + b }\nfn bump() -> int { x = 99 return 1 }\nfn reseat() -> int { xs = [99, 99] return 0 }\nfn key() -> string { n = n + 1 return "k" + str(n) }\nfn main() { print(pair(next(), next())) let ys = [next(), next(), next()] print(ys[0] * 100 + ys[1] * 10 + ys[2]) print(pair(x, bump())) print(x) let p = P(next(), next()) print(p.x * 10 + p.y) print(pair(pair(next(), next()), next())) print(xs[reseat()]) let mut m = map_new() map_set(m, key(), next()) print(join(map_keys(m), ",")) print(map_get(m, "k11")) print(slice("abcdef", next() - 13, next() - 10)) }\n' > $TMPD/ache-argorder.ache
./seed/ache emit-c $TMPD/ache-argorder.ache > $TMPD/ache-argorder.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-argorder $TMPD/ache-argorder.c
out=$($TMPD/ache-argorder) || { echo "FAIL argument evaluation order (rc=$?)"; exit 1; }
[ "$out" = "12
345
101
99
67
900
10
k11
12
abcd" ] || { echo "FAIL argument evaluation order"; exit 1; }
check_diff $TMPD/ache-argorder.ache
emit_diff $TMPD/ache-argorder.ache
# binary operands evaluate left to right too; && and || still
# short-circuit, so the right side of a decided || never runs
printf 'let mut n = 0\nlet mut x = 10\nfn next() -> int { n = n + 1 return n }\nfn bump() -> int { x = 99 return 1 }\nfn word() -> string { n = n + 1 return str(n) }\nfn main() { print(x + bump()) print(next() * 10 + next()) print(word() + word()) print(next() < next()) print(x == bump()) print(next() / next()) print(true || bump() == 1) print(x) }\n' > $TMPD/ache-binorder.ache
./seed/ache emit-c $TMPD/ache-binorder.ache > $TMPD/ache-binorder.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-binorder $TMPD/ache-binorder.c
out=$($TMPD/ache-binorder) || { echo "FAIL binary operand evaluation order (rc=$?)"; exit 1; }
[ "$out" = "11
12
34
1
0
0
1
99" ] || { echo "FAIL binary operand evaluation order"; exit 1; }
check_diff $TMPD/ache-binorder.ache
emit_diff $TMPD/ache-binorder.ache
# a literal xor must compile under -Werror: bare 2LL ^ 1LL in the
# generated C trips gcc -Wxor-used-as-pow
printf 'let g = 2 ^ 1\nlet mut n = 0\nfn next() -> int { n = n + 1 return n }\nfn main() { print(2 ^ 1) print(5 ^ 3) print(g) print(-5 ^ 3) print(next() ^ next()) }\n' > $TMPD/ache-xorlit.ache
./seed/ache emit-c $TMPD/ache-xorlit.ache > $TMPD/ache-xorlit.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-xorlit $TMPD/ache-xorlit.c
out=$($TMPD/ache-xorlit) || { echo "FAIL literal xor (rc=$?)"; exit 1; }
[ "$out" = "3
6
3
-8
3" ] || { echo "FAIL literal xor"; exit 1; }
check_diff $TMPD/ache-xorlit.ache
emit_diff $TMPD/ache-xorlit.ache
# legal Ache that looks like a C bug must still compile under
# -Werror: self-comparisons, a self-assignment and a baseless
# recursive function (dead until called) trip
# -Wtautological-compare, -Wself-assign (clang) and
# -Winfinite-recursion in the generated C
printf 'fn f(n: int) -> int { return f(n + 1) }\nfn main() { let mut x = 5 let b = true x = x print(x == x) print(x < x) print(b == b) print(x) print(1) }\n' > $TMPD/ache-selfcmp.ache
./seed/ache emit-c $TMPD/ache-selfcmp.ache > $TMPD/ache-selfcmp.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-selfcmp $TMPD/ache-selfcmp.c
out=$($TMPD/ache-selfcmp) || { echo "FAIL self-comparison (rc=$?)"; exit 1; }
[ "$out" = "1
0
1
5
1" ] || { echo "FAIL self-comparison"; exit 1; }
check_diff $TMPD/ache-selfcmp.ache
emit_diff $TMPD/ache-selfcmp.ache
# a constant out-of-bounds byte_at/slice is a runtime trap, not
# a compile error: inlined into main, the C compiler can prove
# the access out of bounds and -Werror array-bounds would
# reject generated C for a program check accepted
printf 'fn main() { print(byte_at("ab", 5)) }\n' > $TMPD/ache-oob1.ache
./seed/ache emit-c $TMPD/ache-oob1.ache > $TMPD/ache-oob1.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-oob1 $TMPD/ache-oob1.c
rc=0; err=$($TO $TMPD/ache-oob1 2>&1 >/dev/null) || rc=$?
[ $rc -eq 1 ] && [ "$err" = "byte index out of bounds" ] || { echo "FAIL const byte_at oob rc=$rc err=$err"; exit 1; }
emit_diff $TMPD/ache-oob1.ache
printf 'fn main() { print(slice("ab", 0, 5)) }\n' > $TMPD/ache-oob2.ache
./seed/ache emit-c $TMPD/ache-oob2.ache > $TMPD/ache-oob2.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-oob2 $TMPD/ache-oob2.c
rc=0; err=$($TO $TMPD/ache-oob2 2>&1 >/dev/null) || rc=$?
[ $rc -eq 1 ] && [ "$err" = "slice out of bounds" ] || { echo "FAIL const slice oob rc=$rc err=$err"; exit 1; }
emit_diff $TMPD/ache-oob2.ache
# str_float is the shortest string that parses back to the same
# float; parse_float is strict (no hex, no underscores, no partial
# parses) and reports bad input as NaN, detectable with x != x
printf 'fn main() { print(str_float(0.1)) print(str_float(1.5)) print(str_float(100.0)) print(str_float(0.0001)) print(str_float(0.00001)) print(str_float(123456789.25)) print(parse_float("2.5") + parse_float(" .5e2 ")) print(str_float(parse_float("1e16"))) print(str_float(parse_float("-0.0"))) print(str_float(parse_float("inf"))) print(str_float(parse_float("-inf"))) print(str_float(parse_float("nan"))) let a = parse_float("1_0") print(a != a) let b = parse_float("0x10") print(b != b) let c = parse_float("1e") print(c != c) let d = parse_float("") print(d != d) print(str_float(parse_float("1e999"))) print(parse_float(str_float(0.1)) == 0.1) }\n' > $TMPD/ache-floats.ache
./seed/ache emit-c $TMPD/ache-floats.ache > $TMPD/ache-floats.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-floats $TMPD/ache-floats.c
out=$($TMPD/ache-floats) || { echo "FAIL str_float/parse_float (rc=$?)"; exit 1; }
[ "$out" = "0.1
1.5
100.0
0.0001
1e-05
123456789.25
52.5
1e+16
-0.0
inf
-inf
nan
1
1
1
1
inf
1" ] || { echo "FAIL str_float/parse_float"; exit 1; }
check_diff $TMPD/ache-floats.ache
emit_diff $TMPD/ache-floats.ache
# powers of two have an asymmetric round-trip interval: the
# nearest 16-digit decimal misses it, the neighbour one last-digit
# step away lands inside, so 17 digits would not be shortest
printf 'fn main() { print(str_float(7.120236347223045e-307)) print(str_float(-7.120236347223045e-307)) print(str_float(5.858190679279809e-244)) print(parse_float(str_float(7.120236347223045e-307)) == 7.120236347223045e-307) }\n' > $TMPD/ache-floatpow2.ache
./seed/ache emit-c $TMPD/ache-floatpow2.ache > $TMPD/ache-floatpow2.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-floatpow2 $TMPD/ache-floatpow2.c
out=$($TMPD/ache-floatpow2) || { echo "FAIL str_float power of two (rc=$?)"; exit 1; }
[ "$out" = "7.120236347223045e-307
-7.120236347223045e-307
5.858190679279809e-244
1" ] || { echo "FAIL str_float power of two"; $TMPD/ache-floatpow2; exit 1; }
emit_diff $TMPD/ache-floatpow2.ache
# print and eprint keep their order when both streams land in
# one file: stdout is fully buffered there, stderr is not, so
# eprint flushes stdout before writing
printf 'fn main() { print("out1") eprint("err1") print("out2") eprint(42) }\n' > $TMPD/ache-eprintorder.ache
./seed/ache emit-c $TMPD/ache-eprintorder.ache > $TMPD/ache-eprintorder.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-eprintorder $TMPD/ache-eprintorder.c
$TMPD/ache-eprintorder > $TMPD/ache-eprintorder.out 2>&1
out=$(cat $TMPD/ache-eprintorder.out) || { echo "FAIL print/eprint order (rc=$?)"; exit 1; }
[ "$out" = "out1
err1
out2
42" ] || { echo "FAIL print/eprint order"; cat $TMPD/ache-eprintorder.out; exit 1; }
emit_diff $TMPD/ache-eprintorder.ache
# parse_int is strict like parse_float: surrounding whitespace and a
# sign are fine, anything else traps instead of silently returning a
# partial or saturated value; parse_float accepts +inf like -inf
printf 'fn main() { print(parse_int("42")) print(parse_int(" -7 ")) print(parse_int("+8")) print(parse_int("9223372036854775807")) print(parse_int("-9223372036854775808")) print(parse_int("00012")) print(str_float(parse_float("+inf"))) }\n' > $TMPD/ache-parseint.ache
./seed/ache emit-c $TMPD/ache-parseint.ache > $TMPD/ache-parseint.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-parseint $TMPD/ache-parseint.c
out=$($TMPD/ache-parseint) || { echo "FAIL parse_int valid (rc=$?)"; exit 1; }
[ "$out" = "42
-7
8
9223372036854775807
-9223372036854775808
12
inf" ] || { echo "FAIL parse_int valid"; exit 1; }
check_diff $TMPD/ache-parseint.ache
emit_diff $TMPD/ache-parseint.ache
for bad_int in '' 'abc' '42abc' '0x10' '1_0' '4 2' '-' '+' '9223372036854775808' '-9223372036854775809' '99999999999999999999999'; do
    printf 'fn main() { print(parse_int("%s")) }\n' "$bad_int" > $TMPD/ache-parseint.ache
    ./seed/ache emit-c $TMPD/ache-parseint.ache > $TMPD/ache-parseint.c
    cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-parseint $TMPD/ache-parseint.c
    rc=0; err=$($TMPD/ache-parseint 2>&1 >/dev/null) || rc=$?
    [ $rc -eq 1 ] || { echo "FAIL parse_int($bad_int) rc=$rc"; exit 1; }
    case "$err" in "parse_int: "*) ;; *) echo "FAIL parse_int($bad_int) err=$err"; exit 1;; esac
done
printf 'fn main() { print(str_float(1)) }\n' > $TMPD/ache-strfloatty.ache
expect_fail 1 "str_float(int) accepted" ./seed/ache check $TMPD/ache-strfloatty.ache 2>/dev/null
check_diff $TMPD/ache-strfloatty.ache
printf 'fn main() { print(parse_float(1.5)) }\n' > $TMPD/ache-parsefloatty.ache
expect_fail 1 "parse_float(float) accepted" ./seed/ache check $TMPD/ache-parsefloatty.ache 2>/dev/null
check_diff $TMPD/ache-parsefloatty.ache
printf 'fn main() { print(parse_float("1", "2")) }\n' > $TMPD/ache-parsefloatarity.ache
expect_fail 1 "parse_float arity accepted" ./seed/ache check $TMPD/ache-parsefloatarity.ache 2>/dev/null
check_diff $TMPD/ache-parsefloatarity.ache
# a trapping literal operand still sequences: the left trap fires
# before the right side runs, and a struct assignment expression
# keeps its type name when it becomes a sequenced argument
printf 'fn t(n: int) -> int { print(n) return n }\nfn add2(a: int, b: int) -> int { return a + b }\nfn main() { print(add2(1 / 0, t(2))) }\n' > $TMPD/ache-traporder.ache
./seed/ache emit-c $TMPD/ache-traporder.ache > $TMPD/ache-traporder.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-traporder $TMPD/ache-traporder.c
expect_fail 1 "trap order ran" $TMPD/ache-traporder > $TMPD/ache-traporder.out 2> $TMPD/ache-traporder.err
[ ! -s $TMPD/ache-traporder.out ] || { echo "FAIL right side ran before left trap"; exit 1; }
grep -q "division by zero" $TMPD/ache-traporder.err || { echo "FAIL trap order message"; exit 1; }
emit_diff $TMPD/ache-traporder.ache
printf 'struct Point { x: int, y: int }\nlet mut n = 0\nfn next() -> int { n = n + 1 return n }\nfn take(p: Point, k: int) -> int { return p.x * 10 + p.y + k }\nfn main() { let mut q = Point(0, 0) let p = Point(3, 4) print(take(q = p, next())) print(take(match next() { 2 => q = Point(5, 6), _ => Point(9, 9) }, next())) }\n' > $TMPD/ache-assignarg.ache
./seed/ache emit-c $TMPD/ache-assignarg.ache > $TMPD/ache-assignarg.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-assignarg $TMPD/ache-assignarg.c
out=$($TMPD/ache-assignarg) || { echo "FAIL struct assignment argument (rc=$?)"; exit 1; }
[ "$out" = "35
59" ] || { echo "FAIL struct assignment argument"; exit 1; }
check_diff $TMPD/ache-assignarg.ache
emit_diff $TMPD/ache-assignarg.ache
# fields builtin: split on any run of whitespace, no empty pieces
printf '%s\n' 'fn main() { print(join(fields("  alpha  beta\tgamma\n delta  "), ",")) print(len(fields(""))) print(len(fields("   \t\n "))) print(join(fields("solo"), ",")) let mut ws = fields("a b") push(ws, "c") print(join(ws, "-")) }' > $TMPD/ache-fields.ache
./seed/ache emit-c $TMPD/ache-fields.ache > $TMPD/ache-fields.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-fields $TMPD/ache-fields.c
out=$($TMPD/ache-fields) || { echo "FAIL fields builtin (rc=$?)"; exit 1; }
[ "$out" = "alpha,beta,gamma,delta
0
0
solo
a-b-c" ] || { echo "FAIL fields builtin"; exit 1; }
check_diff $TMPD/ache-fields.ache
emit_diff $TMPD/ache-fields.ache
printf 'fn main() { print(fields(1)) }\n' > $TMPD/ache-fieldsty.ache
expect_fail 1 "fields(int) accepted" ./seed/ache check $TMPD/ache-fieldsty.ache 2>/dev/null
check_diff $TMPD/ache-fieldsty.ache
printf 'fn main() { print(fields("a", "b")) }\n' > $TMPD/ache-fieldsarity.ache
expect_fail 1 "fields arity accepted" ./seed/ache check $TMPD/ache-fieldsarity.ache 2>/dev/null
check_diff $TMPD/ache-fieldsarity.ache
printf 'fn fields(s: string) -> int { return 1 }\nfn main() { print(fields("a")) }\n' > $TMPD/ache-fieldsreserved.ache
expect_fail 1 "fields redefinition accepted" ./seed/ache check $TMPD/ache-fieldsreserved.ache 2>/dev/null
check_diff $TMPD/ache-fieldsreserved.ache
# for over an array snapshots the length at entry: pushing inside the
# body does not extend the iteration (and cannot make it endless)
printf 'fn main() { let mut xs = [1, 2, 3] let mut n = 0 for x in xs { n += 1 push(xs, 9) } print(n) print(len(xs)) let mut ws = ["a", "b"] let mut m = 0 for w in ws { m += 1 push(ws, "z") } print(m) print(len(ws)) for x in xs { print(x) } }\n' > $TMPD/ache-forsnap.ache
./seed/ache emit-c $TMPD/ache-forsnap.ache > $TMPD/ache-forsnap.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-forsnap $TMPD/ache-forsnap.c
out=$($TMPD/ache-forsnap) || { echo "FAIL for length snapshot (rc=$?)"; exit 1; }
[ "$out" = "3
6
2
4
1
2
3
9
9
9" ] || { echo "FAIL for length snapshot"; exit 1; }
check_diff $TMPD/ache-forsnap.ache
emit_diff $TMPD/ache-forsnap.ache
# env_get/env_has: missing reads as "" without trapping; env_has
# distinguishes missing from set-but-empty
printf 'fn main() { print(env_get("ACHE_TEST_SET")) print(env_has("ACHE_TEST_SET")) print(len(env_get("ACHE_TEST_EMPTY"))) print(env_has("ACHE_TEST_EMPTY")) print(len(env_get("ACHE_TEST_MISSING_XYZ"))) print(env_has("ACHE_TEST_MISSING_XYZ")) }\n' > $TMPD/ache-env.ache
./seed/ache emit-c $TMPD/ache-env.ache > $TMPD/ache-env.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-env $TMPD/ache-env.c
out=$(ACHE_TEST_SET=hello ACHE_TEST_EMPTY= $TMPD/ache-env) || { echo "FAIL env builtins (rc=$?)"; exit 1; }
[ "$out" = "hello
1
0
1
0
0" ] || { echo "FAIL env builtins"; exit 1; }
check_diff $TMPD/ache-env.ache
emit_diff $TMPD/ache-env.ache
reject "env_get int arg" 'fn main() { print(env_get(1)) }'
check_diff $TMPD/ache-reject.ache
reject "env_has arity" 'fn main() { print(env_has("A", "B")) }'
check_diff $TMPD/ache-reject.ache
reject "env_get redefinition" 'fn env_get(s: string) -> string { return s } fn main() { print(env_get("A")) }'
check_diff $TMPD/ache-reject.ache
# append_file: creates, then appends without truncating; failure is
# false, not a trap (same contract as write_file)
printf 'fn main() { print(write_file("%s/ache-append.txt", "one\\n")) print(append_file("%s/ache-append.txt", "two\\n")) print(append_file("%s/ache-append.txt", "three\\n")) print(read_file("%s/ache-append.txt")) print(append_file("%s/ache-no-such-dir/x.txt", "x")) }\n' "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" > $TMPD/ache-append.ache
./seed/ache emit-c $TMPD/ache-append.ache > $TMPD/ache-append.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-append $TMPD/ache-append.c
out=$($TMPD/ache-append) || { echo "FAIL append_file builtin (rc=$?)"; exit 1; }
[ "$out" = "1
1
1
one
two
three

0" ] || { echo "FAIL append_file builtin"; exit 1; }
check_diff $TMPD/ache-append.ache
emit_diff $TMPD/ache-append.ache
reject "append_file int arg" 'fn main() { print(append_file("/tmp/x", 1)) }'
check_diff $TMPD/ache-reject.ache
reject "append_file arity" 'fn main() { print(append_file("/tmp/x")) }'
check_diff $TMPD/ache-reject.ache
reject "append_file redefinition" 'fn append_file(p: string, d: string) -> bool { return true } fn main() { print(append_file("a", "b")) }'
check_diff $TMPD/ache-reject.ache
# write_bytes: binary output strings cannot hold (NUL included);
# IO failure is false like write_file, an empty array writes an
# empty file. make_executable adds execute bits and reports a
# missing file as false.
printf 'fn main() { print(write_bytes("%s/ache-bytes.bin", [0, 1, 255, 65, 0, 10])) print(write_bytes("%s/ache-no-such-dir/x.bin", [1])) print(write_bytes("%s/ache-empty.bin", [])) print(write_file("%s/ache-script.sh", "#!/bin/sh\\necho from-script\\n")) print(make_executable("%s/ache-script.sh")) print(make_executable("%s/ache-no-such-file")) }\n' "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" > $TMPD/ache-bytes.ache
./seed/ache emit-c $TMPD/ache-bytes.ache > $TMPD/ache-bytes.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-bytes $TMPD/ache-bytes.c
out=$($TMPD/ache-bytes) || { echo "FAIL write_bytes/make_executable builtin (rc=$?)"; exit 1; }
[ "$out" = "1
0
1
1
1
0" ] || { echo "FAIL write_bytes/make_executable builtin"; exit 1; }
out=$(od -An -tu1 $TMPD/ache-bytes.bin | tr -s ' ') || { echo "FAIL write_bytes content (rc=$?)"; exit 1; }
[ "$out" = " 0 1 255 65 0 10" ] || { echo "FAIL write_bytes content"; exit 1; }
[ ! -s $TMPD/ache-empty.bin ] || { echo "FAIL write_bytes empty"; exit 1; }
out=$($TMPD/ache-script.sh) || { echo "FAIL make_executable did not chmod +x (rc=$?)"; exit 1; }
[ "$out" = "from-script" ] || { echo "FAIL make_executable did not chmod +x"; exit 1; }
check_diff $TMPD/ache-bytes.ache
emit_diff $TMPD/ache-bytes.ache
# a byte outside 0..255 is a program bug: it traps before the file
# is touched, so the previous content survives
printf 'fn main() { print(write_file("%s/ache-bytes-keep.bin", "keep")) print(write_bytes("%s/ache-bytes-keep.bin", [65, 256])) }\n' "$TMPD" "$TMPD" > $TMPD/ache-bytes-bad.ache
./seed/ache emit-c $TMPD/ache-bytes-bad.ache > $TMPD/ache-bytes-bad.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-bytes-bad $TMPD/ache-bytes-bad.c
rc=0; $TMPD/ache-bytes-bad > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL write_bytes bad byte rc=$rc"; exit 1; }
out=$(cat $TMPD/ache-bytes-keep.bin) || { echo "FAIL write_bytes bad byte truncated file (rc=$?)"; exit 1; }
[ "$out" = "keep" ] || { echo "FAIL write_bytes bad byte truncated file"; exit 1; }
emit_diff $TMPD/ache-bytes-bad.ache
reject "write_bytes string arg" 'fn main() { print(write_bytes("/tmp/x", "abc")) }'
check_diff $TMPD/ache-reject.ache
reject "write_bytes arity" 'fn main() { print(write_bytes("/tmp/x")) }'
check_diff $TMPD/ache-reject.ache
reject "write_bytes redefinition" 'fn write_bytes(p: string, b: int) -> bool { return true } fn main() { print(write_bytes("a", [1])) }'
check_diff $TMPD/ache-reject.ache
reject "make_executable int arg" 'fn main() { print(make_executable(1)) }'
check_diff $TMPD/ache-reject.ache
reject "make_executable arity" 'fn main() { print(make_executable("a", "b")) }'
check_diff $TMPD/ache-reject.ache
reject "make_executable redefinition" 'fn make_executable(p: string) -> bool { return true } fn main() { print(make_executable("a")) }'
check_diff $TMPD/ache-reject.ache
# sort: int array in place, ascending; duplicates, negatives and
# near-int64 extremes (comparator must not subtract); empty and
# single-element arrays are no-ops; aliases see the sorted order
printf 'fn main() { let mut xs = [5, -1, 3, 3, 0, 9223372036854775807 - 1, -9223372036854775807] sort(xs) for x in xs { print(x) } let mut empty = [] sort(empty) print(len(empty)) let mut one = [42] sort(one) print(one[0]) let mut ys = [3, 1, 2] let zs = ys sort(ys) print(zs[0]) print(zs[2]) }\n' > $TMPD/ache-sort.ache
./seed/ache emit-c $TMPD/ache-sort.ache > $TMPD/ache-sort.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-sort $TMPD/ache-sort.c
out=$($TMPD/ache-sort) || { echo "FAIL sort builtin (rc=$?)"; exit 1; }
[ "$out" = "-9223372036854775807
-1
0
3
3
5
9223372036854775806
0
42
1
3" ] || { echo "FAIL sort builtin"; exit 1; }
check_diff $TMPD/ache-sort.ache
emit_diff $TMPD/ache-sort.ache
reject "sort string array" 'fn main() { let mut xs = ["b", "a"] sort(xs) }'
check_diff $TMPD/ache-reject.ache
reject "sort immutable" 'fn main() { let xs = [2, 1] sort(xs) }'
check_diff $TMPD/ache-reject.ache
reject "sort temporary" 'fn main() { sort([2, 1]) }'
check_diff $TMPD/ache-reject.ache
reject "sort arity" 'fn main() { let mut xs = [2, 1] sort(xs, xs) }'
check_diff $TMPD/ache-reject.ache
reject "sort int arg" 'fn main() { let mut x = 1 sort(x) }'
check_diff $TMPD/ache-reject.ache
reject "sort redefinition" 'fn sort(xs: int) { } fn main() { }'
check_diff $TMPD/ache-reject.ache
reject "sort is void" 'fn main() { let mut xs = [2, 1] print(sort(xs)) }'
check_diff $TMPD/ache-reject.ache
# read_line keeps the trailing newline so an empty line ("\n") is
# distinct from EOF (""); read_stdin takes the rest. NUL traps.
printf 'fn main() { let a = read_line() print(len(a)) print(a) let b = read_line() print(len(b)) let c = read_stdin() print(len(c)) print(c) print(len(read_line())) }\n' > $TMPD/ache-stdin.ache
./seed/ache emit-c $TMPD/ache-stdin.ache > $TMPD/ache-stdin.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-stdin $TMPD/ache-stdin.c
out=$(printf 'hello\n\nlast-no-newline' | $TMPD/ache-stdin) || { echo "FAIL read_line/read_stdin (rc=$?)"; exit 1; }
[ "$out" = "6
hello

1
15
last-no-newline
0" ] || { echo "FAIL read_line/read_stdin"; exit 1; }
out=$(printf '' | $TMPD/ache-stdin) || { echo "FAIL read_line EOF (rc=$?)"; exit 1; }
[ "$out" = "0

0
0

0" ] || { echo "FAIL read_line EOF"; exit 1; }
rc=0; printf 'a\0b\n' | $TMPD/ache-stdin > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL read_line NUL rc=$rc"; exit 1; }
# /dev/stdin, /dev/stdout, /dev/stderr name the standard streams:
# read_file("/dev/stdin") continues where read_line stopped instead
# of skipping its buffer, and write_file("/dev/stdout") interleaves
# with print instead of overwriting it when redirected. The wrong
# direction is refused: writing /dev/stdin must not truncate the
# input file, reading /dev/stdout is an IO error.
printf 'fn main() { let a = read_line() print(a) let rest = read_file("/dev/stdin") print(len(rest)) print(rest) }\n' > $TMPD/ache-alias-in.ache
./seed/ache emit-c $TMPD/ache-alias-in.ache > $TMPD/ache-alias-in.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-alias-in $TMPD/ache-alias-in.c
out=$(printf 'line1\nrest-here\n' | $TMPD/ache-alias-in) || { echo "FAIL read_file /dev/stdin after read_line (rc=$?)"; exit 1; }
[ "$out" = "line1

10
rest-here" ] || { echo "FAIL read_file /dev/stdin after read_line"; exit 1; }
printf 'fn main() { print("first") print(write_file("/dev/stdout", "second\\n")) print(append_file("/dev/stderr", "to-err\\n")) print(write_bytes("/dev/stdout", [116, 104, 105, 114, 100, 10])) print("fourth") }\n' > $TMPD/ache-alias-out.ache
./seed/ache emit-c $TMPD/ache-alias-out.ache > $TMPD/ache-alias-out.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-alias-out $TMPD/ache-alias-out.c
$TMPD/ache-alias-out > $TMPD/ache-alias-out.txt 2> $TMPD/ache-alias-err.txt
out=$(cat $TMPD/ache-alias-out.txt) || { echo "FAIL write_file /dev/stdout interleave (rc=$?)"; exit 1; }
[ "$out" = "first
second
1
1
third
1
fourth" ] || { echo "FAIL write_file /dev/stdout interleave"; cat $TMPD/ache-alias-out.txt; exit 1; }
out=$(cat $TMPD/ache-alias-err.txt) || { echo "FAIL append_file /dev/stderr (rc=$?)"; exit 1; }
[ "$out" = "to-err" ] || { echo "FAIL append_file /dev/stderr"; exit 1; }
# writing /dev/stderr flushes stdout first (like eprint), so the
# two keep program order when redirected to one file
printf 'fn main() { print("first") print(write_file("/dev/stderr", "second\\n")) print("third") }\n' > $TMPD/ache-alias-order.ache
./seed/ache emit-c $TMPD/ache-alias-order.ache > $TMPD/ache-alias-order.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-alias-order $TMPD/ache-alias-order.c
$TMPD/ache-alias-order > $TMPD/ache-alias-order.txt 2>&1
out=$(cat $TMPD/ache-alias-order.txt) || { echo "FAIL write_file /dev/stderr order (rc=$?)"; exit 1; }
[ "$out" = "first
second
1
third" ] || { echo "FAIL write_file /dev/stderr order"; cat $TMPD/ache-alias-order.txt; exit 1; }
printf 'keep-me\n' > $TMPD/ache-alias-keep.txt
printf 'fn main() { print(write_file("/dev/stdin", "boom")) print(append_file("/dev/stdin", "boom")) print(write_bytes("/dev/stdin", [66])) }\n' > $TMPD/ache-alias-wrong.ache
./seed/ache emit-c $TMPD/ache-alias-wrong.ache > $TMPD/ache-alias-wrong.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-alias-wrong $TMPD/ache-alias-wrong.c
out=$($TMPD/ache-alias-wrong < $TMPD/ache-alias-keep.txt) || { echo "FAIL write /dev/stdin refused (rc=$?)"; exit 1; }
[ "$out" = "0
0
0" ] || { echo "FAIL write /dev/stdin refused"; exit 1; }
out=$(cat $TMPD/ache-alias-keep.txt) || { echo "FAIL write /dev/stdin truncated input (rc=$?)"; exit 1; }
[ "$out" = "keep-me" ] || { echo "FAIL write /dev/stdin truncated input"; exit 1; }
printf 'fn main() { print(read_file("/dev/stdout")) }\n' > $TMPD/ache-alias-rdout.ache
./seed/ache emit-c $TMPD/ache-alias-rdout.ache > $TMPD/ache-alias-rdout.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-alias-rdout $TMPD/ache-alias-rdout.c
expect_fail 2 "read_file /dev/stdout" $TMPD/ache-alias-rdout > $TMPD/ache-alias-rdout.txt 2>/dev/null
# On a terminal, Ctrl-D ends one read_line; it must not poison later
# reads (EOF flag cleared). Needs a pty, so drive it with python3
# when available: lengths must come out 4, 0, 4.
if command -v python3 > /dev/null 2>&1; then
printf 'fn main() { print(len(read_line())) print(len(read_line())) print(len(read_line())) }\n' > $TMPD/ache-tty.ache
./seed/ache emit-c $TMPD/ache-tty.ache > $TMPD/ache-tty.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-tty $TMPD/ache-tty.c
python3 - <<'PYEOF' || { echo "FAIL read_line tty EOF not cleared"; exit 1; }
import os, pty, select, sys, termios, time
m, s = pty.openpty()
attrs = termios.tcgetattr(s)
attrs[3] &= ~termios.ECHO
termios.tcsetattr(s, termios.TCSANOW, attrs)
pid = os.fork()
if pid == 0:
    os.setsid()
    os.dup2(s, 0); os.dup2(s, 1); os.dup2(s, 2)
    os.close(m); os.close(s)
    tty = os.environ["TMPD"] + "/ache-tty"
    os.execv(tty, [tty])
os.close(s)
out = b""
def drain():
    global out
    end = time.time() + 5
    while time.time() < end:
        r, _, _ = select.select([m], [], [], 0.1)
        if r:
            try: data = os.read(m, 4096)
            except OSError: break
            if not data: break
            out += data
            end = time.time() + 0.3
os.write(m, b"one\n"); drain()
os.write(m, b"\x04"); drain()
os.write(m, b"two\n"); drain()
_, status = os.waitpid(pid, 0)
sys.exit(0 if out == b"4\r\n0\r\n4\r\n" and os.waitstatus_to_exitcode(status) == 0 else 1)
PYEOF
fi
check_diff $TMPD/ache-stdin.ache
emit_diff $TMPD/ache-stdin.ache
reject "read_line arity" 'fn main() { print(read_line(1)) }'
check_diff $TMPD/ache-reject.ache
reject "read_stdin arity" 'fn main() { print(read_stdin("x")) }'
check_diff $TMPD/ache-reject.ache
reject "read_line redefinition" 'fn read_line() -> string { return "" } fn main() { print(read_line()) }'
check_diff $TMPD/ache-reject.ache
# list_dir: names sorted bytewise, dotfiles in, "." and ".." out,
# empty directory is an empty array, a missing one traps.
rm -rf $TMPD/ache-dirtest && mkdir -p $TMPD/ache-dirtest/sub
touch $TMPD/ache-dirtest/b.txt $TMPD/ache-dirtest/a.txt $TMPD/ache-dirtest/.hidden
printf 'fn main() { print(join(list_dir("%s/ache-dirtest"), ",")) print(len(list_dir("%s/ache-dirtest/sub"))) }\n' "$TMPD" "$TMPD" > $TMPD/ache-listdir.ache
./seed/ache emit-c $TMPD/ache-listdir.ache > $TMPD/ache-listdir.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-listdir $TMPD/ache-listdir.c
out=$($TMPD/ache-listdir) || { echo "FAIL list_dir (rc=$?)"; exit 1; }
[ "$out" = ".hidden,a.txt,b.txt,sub
0" ] || { echo "FAIL list_dir"; exit 1; }
printf 'fn main() { print(len(list_dir("%s/ache-no-such-dir-xyz"))) }\n' "$TMPD" > $TMPD/ache-listdir.ache
./seed/ache emit-c $TMPD/ache-listdir.ache > $TMPD/ache-listdir.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-listdir $TMPD/ache-listdir.c
rc=0; err=$($TMPD/ache-listdir 2>&1 >/dev/null) || rc=$?
[ $rc -eq 2 ] && [ "$err" = "cannot open directory $TMPD/ache-no-such-dir-xyz" ] || { echo "FAIL list_dir missing rc=$rc err=$err"; exit 1; }
printf 'fn main() { print(join(list_dir("%s/ache-dirtest"), ",")) }\n' "$TMPD" > $TMPD/ache-listdir.ache
check_diff $TMPD/ache-listdir.ache
emit_diff $TMPD/ache-listdir.ache
reject "list_dir arity" 'fn main() { print(len(list_dir())) }'
check_diff $TMPD/ache-reject.ache
reject "list_dir type" 'fn main() { print(len(list_dir(1))) }'
check_diff $TMPD/ache-reject.ache
reject "list_dir redefinition" 'fn list_dir(p: string) -> int { return 0 } fn main() { print(1) }'
check_diff $TMPD/ache-reject.ache
# path_join/path_dir/path_base: pure '/' string ops, no "." or ".."
# normalization, join is not a sandbox (absolute second arg wins).
printf 'fn main() { print("[" + path_join("a", "b") + "]") print("[" + path_join("a//", "b") + "]") print("[" + path_join("/", "b") + "]") print("[" + path_join("a", "/b") + "]") print("[" + path_join("", "b") + "]") print("[" + path_join("a", "") + "]") print("[" + path_join("", "") + "]") print("[" + path_dir("a/b.txt") + "]") print("[" + path_dir("b.txt") + "]") print("[" + path_dir("/b.txt") + "]") print("[" + path_dir("a/b/") + "]") print("[" + path_dir("a//b") + "]") print("[" + path_dir("/") + "]") print("[" + path_dir("") + "]") print("[" + path_base("a/b.txt") + "]") print("[" + path_base("a/b/") + "]") print("[" + path_base("/") + "]") print("[" + path_base("") + "]") }\n' > $TMPD/ache-path.ache
./seed/ache emit-c $TMPD/ache-path.ache > $TMPD/ache-path.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-path $TMPD/ache-path.c
out=$($TMPD/ache-path) || { echo "FAIL path helpers (rc=$?)"; exit 1; }
[ "$out" = "[a/b]
[a/b]
[/b]
[/b]
[b]
[a]
[]
[a]
[]
[/]
[a]
[a]
[/]
[]
[b.txt]
[b]
[]
[]" ] || { echo "FAIL path helpers"; exit 1; }
check_diff $TMPD/ache-path.ache
emit_diff $TMPD/ache-path.ache
reject "path_join arity" 'fn main() { print(path_join("a")) }'
check_diff $TMPD/ache-reject.ache
reject "path_dir type" 'fn main() { print(path_dir(1)) }'
check_diff $TMPD/ache-reject.ache
reject "path_base redefinition" 'fn path_base(p: string) -> string { return p } fn main() { print(1) }'
check_diff $TMPD/ache-reject.ache
# path_ext keeps the dot; leading dots of the base are not an
# extension and a dot in a directory part does not count.
printf 'fn main() { print("[" + path_ext("a/b.tar.gz") + "]") print("[" + path_stem("a/b.tar.gz") + "]") print("[" + path_ext(".gitignore") + "]") print("[" + path_stem(".gitignore") + "]") print("[" + path_ext("a/.hidden.txt") + "]") print("[" + path_stem("a/.hidden.txt") + "]") print("[" + path_ext("b.") + "]") print("[" + path_stem("b.") + "]") print("[" + path_ext("a.b/c") + "]") print("[" + path_ext("..") + "]") print("[" + path_stem("..") + "]") print("[" + path_ext("/") + "]") print("[" + path_stem("a/b/") + "]") }\n' > $TMPD/ache-ext.ache
./seed/ache emit-c $TMPD/ache-ext.ache > $TMPD/ache-ext.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-ext $TMPD/ache-ext.c
out=$($TMPD/ache-ext) || { echo "FAIL path_ext/path_stem (rc=$?)"; exit 1; }
[ "$out" = "[.gz]
[b.tar]
[]
[.gitignore]
[.txt]
[.hidden]
[.]
[b]
[]
[]
[..]
[]
[b]" ] || { echo "FAIL path_ext/path_stem"; exit 1; }
check_diff $TMPD/ache-ext.ache
emit_diff $TMPD/ache-ext.ache
reject "path_ext arity" 'fn main() { print(path_ext("a", "b")) }'
check_diff $TMPD/ache-reject.ache
reject "path_stem type" 'fn main() { print(path_stem(1)) }'
check_diff $TMPD/ache-reject.ache
reject "path_ext redefinition" 'fn path_ext(p: string) -> string { return p } fn main() { print(1) }'
check_diff $TMPD/ache-reject.ache
# to_bytes/from_bytes: string <-> byte array roundtrip, empty string,
# high bytes, and a pushed byte; from_bytes traps on 0 (a string
# cannot hold NUL, like chr) and on values outside 1..255.
printf 'fn main() { let bs = to_bytes("Hi") print(len(bs)) print(bs[0]) print(bs[1]) print(from_bytes(bs)) print(len(to_bytes(""))) print("[" + from_bytes([]) + "]") let hi = to_bytes(chr(200) + chr(255)) print(hi[0]) print(hi[1]) print(len(from_bytes(hi))) let mut grown = to_bytes("A") push(grown, 66) print(from_bytes(grown)) }\n' > $TMPD/ache-tobytes.ache
./seed/ache emit-c $TMPD/ache-tobytes.ache > $TMPD/ache-tobytes.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-tobytes $TMPD/ache-tobytes.c
out=$($TMPD/ache-tobytes) || { echo "FAIL to_bytes/from_bytes (rc=$?)"; exit 1; }
[ "$out" = "2
72
105
Hi
0
[]
200
255
2
AB" ] || { echo "FAIL to_bytes/from_bytes"; exit 1; }
check_diff $TMPD/ache-tobytes.ache
emit_diff $TMPD/ache-tobytes.ache
for bad in 'fn main() { print(from_bytes([65, 0, 66])) }' 'fn main() { print(from_bytes([256])) }' 'fn main() { print(from_bytes([-1])) }'; do
    printf '%s\n' "$bad" > $TMPD/ache-tobytesbad.ache
    ./seed/ache emit-c $TMPD/ache-tobytesbad.ache > $TMPD/ache-tobytesbad.c
    cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-tobytesbad $TMPD/ache-tobytesbad.c
    expect_fail 1 "from_bytes trap: $bad" $TMPD/ache-tobytesbad 2>/dev/null
done
reject "to_bytes arity" 'fn main() { print(len(to_bytes("a", "b"))) }'
check_diff $TMPD/ache-reject.ache
reject "from_bytes type" 'fn main() { print(from_bytes("ab")) }'
check_diff $TMPD/ache-reject.ache
reject "to_bytes redefinition" 'fn to_bytes(s: string) -> int { return 1 } fn main() { print(1) }'
check_diff $TMPD/ache-reject.ache
# file_exists/is_dir: stat-based probes, false (never a trap) for a
# missing path; a directory exists and is_dir, a file exists only.
mkdir -p $TMPD/ache-probe-dir
printf 'x' > $TMPD/ache-probe-dir/f.txt
printf 'fn main() { print(file_exists("%s/ache-probe-dir/f.txt")) print(is_dir("%s/ache-probe-dir/f.txt")) print(file_exists("%s/ache-probe-dir")) print(is_dir("%s/ache-probe-dir")) print(file_exists("%s/ache-no-such-path-xyz")) print(is_dir("%s/ache-no-such-path-xyz")) print(file_exists("")) }\n' "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" > $TMPD/ache-probe.ache
./seed/ache emit-c $TMPD/ache-probe.ache > $TMPD/ache-probe.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-probe $TMPD/ache-probe.c
out=$($TMPD/ache-probe) || { echo "FAIL file_exists/is_dir (rc=$?)"; exit 1; }
[ "$out" = "1
0
1
1
0
0
0" ] || { echo "FAIL file_exists/is_dir"; exit 1; }
check_diff $TMPD/ache-probe.ache
emit_diff $TMPD/ache-probe.ache
reject "is_dir type" 'fn main() { print(is_dir(1)) }'
check_diff $TMPD/ache-reject.ache
reject "file_exists redefinition" 'fn file_exists(p: string) -> bool { return true } fn main() { print(1) }'
check_diff $TMPD/ache-reject.ache
# is_file: regular files only; a directory, a fifo, a missing path,
# and a broken symlink are false, a symlink to a file is true.
rm -rf $TMPD/ache-isfile
mkdir -p $TMPD/ache-isfile
printf 'x' > $TMPD/ache-isfile/f.txt
mkfifo $TMPD/ache-isfile/pipe
ln -s $TMPD/ache-isfile/f.txt $TMPD/ache-isfile/link
ln -s $TMPD/ache-isfile/gone.txt $TMPD/ache-isfile/broken
printf 'fn main() { print(is_file("%s/ache-isfile/f.txt")) print(is_file("%s/ache-isfile")) print(is_file("%s/ache-isfile/pipe")) print(is_file("%s/ache-isfile/link")) print(is_file("%s/ache-isfile/broken")) print(is_file("%s/ache-no-such-path-xyz")) print(is_file("")) }\n' "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" > $TMPD/ache-isfile.ache
./seed/ache emit-c $TMPD/ache-isfile.ache > $TMPD/ache-isfile.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-isfile-bin $TMPD/ache-isfile.c
out=$($TMPD/ache-isfile-bin) || { echo "FAIL is_file (rc=$?)"; exit 1; }
[ "$out" = "1
0
0
1
0
0
0" ] || { echo "FAIL is_file"; exit 1; }
check_diff $TMPD/ache-isfile.ache
emit_diff $TMPD/ache-isfile.ache
reject "is_file type" 'fn main() { print(is_file(1)) }'
check_diff $TMPD/ache-reject.ache
reject "is_file redefinition" 'fn is_file(p: string) -> bool { return true } fn main() { print(1) }'
check_diff $TMPD/ache-reject.ache
# file_size: byte size of a regular file (empty file is 0, symlink
# follows to the target size); -1, never a trap, for a directory, a
# fifo, a broken symlink, a missing path, and the empty path.
printf 'hello' > $TMPD/ache-isfile/five.txt
: > $TMPD/ache-isfile/empty.txt
printf 'fn main() { print(file_size("%s/ache-isfile/five.txt")) print(file_size("%s/ache-isfile/empty.txt")) print(file_size("%s/ache-isfile/link")) print(file_size("%s/ache-isfile")) print(file_size("%s/ache-isfile/pipe")) print(file_size("%s/ache-isfile/broken")) print(file_size("%s/ache-no-such-path-xyz")) print(file_size("")) }\n' "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" > $TMPD/ache-fsize.ache
./seed/ache emit-c $TMPD/ache-fsize.ache > $TMPD/ache-fsize.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-fsize-bin $TMPD/ache-fsize.c
out=$($TMPD/ache-fsize-bin) || { echo "FAIL file_size (rc=$?)"; exit 1; }
[ "$out" = "5
0
1
-1
-1
-1
-1
-1" ] || { echo "FAIL file_size"; exit 1; }
check_diff $TMPD/ache-fsize.ache
emit_diff $TMPD/ache-fsize.ache
reject "file_size type" 'fn main() { print(file_size(1)) }'
check_diff $TMPD/ache-reject.ache
reject "file_size redefinition" 'fn file_size(p: string) -> int { return 1 } fn main() { print(1) }'
check_diff $TMPD/ache-reject.ache
# A local binding may not shadow a builtin name (let, parameter, for
# variable, match bind): a call to that name always dispatches to the
# builtin, so the binding would silently not be what is called. The
# same rule globals and functions already had.
reject "let shadows builtin" 'fn main() { let mkdir = 1 print(mkdir) }'
check_diff $TMPD/ache-reject.ache
reject "param shadows builtin" 'fn f(len: int) -> int { return len } fn main() { print(f(3)) }'
check_diff $TMPD/ache-reject.ache
reject "for shadows builtin" 'fn main() { for print in 0..2 { print(print) } }'
check_diff $TMPD/ache-reject.ache
reject "match bind shadows builtin" 'enum E { A(int), B } fn main() { let e = E.A(1) print(match e { E.A(str) => str, E.B => 0 }) }'
check_diff $TMPD/ache-reject.ache
# A struct is constructed by calling its name, so a struct named like
# a builtin could never be constructed; an enum is constructed
# through field access, so an enum name may be a builtin.
reject "struct shadows builtin" 'struct len { x: int } fn main() { print(1) }'
check_diff $TMPD/ache-reject.ache
# A primitive type name always means the primitive in an annotation,
# so no struct or enum may take one either.
reject "struct named int" 'struct int { x: int } fn main() { print(1) }'
check_diff $TMPD/ache-reject.ache
reject "enum named string" 'enum string { A } fn main() { print(1) }'
check_diff $TMPD/ache-reject.ache
reject "struct named bool" 'struct bool { x: int } fn main() { print(1) }'
check_diff $TMPD/ache-reject.ache
reject "enum named float" 'enum float { A B } fn main() { print(1) }'
check_diff $TMPD/ache-reject.ache
printf 'enum len { A(int), B } fn main() { let e = len.A(7) print(match e { len.A(v) => v, len.B => 0 }) print(len("abc")) }\n' > $TMPD/ache-enum-builtin.ache
check_diff $TMPD/ache-enum-builtin.ache
emit_diff $TMPD/ache-enum-builtin.ache
./seed/ache emit-c $TMPD/ache-enum-builtin.ache > $TMPD/ache-enum-builtin.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-enum-builtin $TMPD/ache-enum-builtin.c
out=$($TMPD/ache-enum-builtin) || { echo "FAIL enum named like a builtin (rc=$?)"; exit 1; }
[ "$out" = "7
3" ] || { echo "FAIL enum named like a builtin"; exit 1; }
# mkdir/remove_file: single level, false (never a trap) when the
# directory exists, the parent is missing, the path is missing, or
# remove_file is aimed at a directory; a symlink is unlinked itself,
# its target stays.
rm -rf $TMPD/ache-fsops $TMPD/ache-fsops-link
printf 'keep' > $TMPD/ache-fsops-target.txt
ln -s $TMPD/ache-fsops-target.txt $TMPD/ache-fsops-link
printf 'fn main() { print(mkdir("%s/ache-fsops")) print(mkdir("%s/ache-fsops")) print(mkdir("%s/ache-fsops/a/b")) print(is_dir("%s/ache-fsops")) print(write_file("%s/ache-fsops/f.txt", "x")) print(remove_file("%s/ache-fsops")) print(remove_file("%s/ache-fsops/f.txt")) print(remove_file("%s/ache-fsops/f.txt")) print(remove_file("%s/ache-fsops-link")) print(read_file("%s/ache-fsops-target.txt")) print(mkdir("")) print(remove_file("")) }\n' "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" > $TMPD/ache-fsops.ache
./seed/ache emit-c $TMPD/ache-fsops.ache > $TMPD/ache-fsops.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-fsops-bin $TMPD/ache-fsops.c
out=$($TMPD/ache-fsops-bin) || { echo "FAIL mkdir/remove_file (rc=$?)"; exit 1; }
[ "$out" = "1
0
0
1
1
0
1
0
1
keep
0
0" ] || { echo "FAIL mkdir/remove_file"; exit 1; }
[ -d $TMPD/ache-fsops ] && [ ! -e $TMPD/ache-fsops-link ] || { echo "FAIL mkdir/remove_file state"; exit 1; }
check_diff $TMPD/ache-fsops.ache
emit_diff $TMPD/ache-fsops.ache
reject "mkdir type" 'fn main() { print(mkdir(1)) }'
check_diff $TMPD/ache-reject.ache
reject "remove_file redefinition" 'fn remove_file(p: string) -> bool { return true } fn main() { print(1) }'
check_diff $TMPD/ache-reject.ache
# rename_file: moves a file, atomically replaces an existing
# destination file, refuses a directory source or destination, and
# moves a symlink itself (even a broken one) without following it.
# Missing source and empty paths are false, never a trap.
rm -rf $TMPD/ache-rename $TMPD/ache-rename-link $TMPD/ache-rename-broken
mkdir -p $TMPD/ache-rename/sub
printf 'old' > $TMPD/ache-rename/a.txt
printf 'victim' > $TMPD/ache-rename/b.txt
ln -s $TMPD/ache-rename/b.txt $TMPD/ache-rename-link
ln -s $TMPD/ache-rename/no-such-target $TMPD/ache-rename-broken
printf 'fn main() { print(rename_file("%s/ache-rename/a.txt", "%s/ache-rename/b.txt")) print(read_file("%s/ache-rename/b.txt")) print(file_exists("%s/ache-rename/a.txt")) print(rename_file("%s/ache-rename/sub", "%s/ache-rename/sub2")) print(is_dir("%s/ache-rename/sub")) print(rename_file("%s/ache-rename/b.txt", "%s/ache-rename/sub")) print(rename_file("%s/ache-rename-link", "%s/ache-rename/link2")) print(read_file("%s/ache-rename/link2")) print(rename_file("%s/ache-rename-broken", "%s/ache-rename/broken2")) print(remove_file("%s/ache-rename/broken2")) print(rename_file("%s/ache-rename/missing.txt", "%s/ache-rename/c.txt")) print(rename_file("", "%s/ache-rename/c.txt")) print(rename_file("%s/ache-rename/b.txt", "")) }\n' "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" "$TMPD" > $TMPD/ache-rename.ache
./seed/ache emit-c $TMPD/ache-rename.ache > $TMPD/ache-rename.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-rename-bin $TMPD/ache-rename.c
out=$($TMPD/ache-rename-bin) || { echo "FAIL rename_file (rc=$?)"; exit 1; }
[ "$out" = "1
old
0
0
1
0
1
old
1
1
0
0
0" ] || { echo "FAIL rename_file"; exit 1; }
[ -L $TMPD/ache-rename/link2 ] && [ ! -e $TMPD/ache-rename-link ] || { echo "FAIL rename_file symlink state"; exit 1; }
check_diff $TMPD/ache-rename.ache
emit_diff $TMPD/ache-rename.ache
reject "rename_file type" 'fn main() { print(rename_file("a", 1)) }'
check_diff $TMPD/ache-reject.ache
reject "rename_file arity" 'fn main() { print(rename_file("a")) }'
check_diff $TMPD/ache-reject.ache
reject "rename_file redefinition" 'fn rename_file(a: string, b: string) -> bool { return true } fn main() { print(1) }'
check_diff $TMPD/ache-reject.ache
# now_ms is wall-clock epoch ms; monotonic_ms never goes backwards;
# sleep_ms waits at least roughly the requested time (lower bound
# only, scheduling may overshoot) and traps on a negative duration.
printf 'fn main() { print(now_ms() > 1700000000000) let a = monotonic_ms() sleep_ms(20) let b = monotonic_ms() print(b >= a) print(b - a >= 10) }\n' > $TMPD/ache-time.ache
./seed/ache emit-c $TMPD/ache-time.ache > $TMPD/ache-time.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-time $TMPD/ache-time.c
out=$($TMPD/ache-time) || { echo "FAIL time builtins (rc=$?)"; exit 1; }
[ "$out" = "1
1
1" ] || { echo "FAIL time builtins"; exit 1; }
check_diff $TMPD/ache-time.ache
emit_diff $TMPD/ache-time.ache
printf 'fn main() { sleep_ms(-1) }\n' > $TMPD/ache-sleepneg.ache
./seed/ache emit-c $TMPD/ache-sleepneg.ache > $TMPD/ache-sleepneg.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-sleepneg $TMPD/ache-sleepneg.c
rc=0; $TMPD/ache-sleepneg > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL sleep_ms negative rc=$rc"; exit 1; }
reject "now_ms arity" 'fn main() { print(now_ms(1)) }'
check_diff $TMPD/ache-reject.ache
reject "sleep_ms type" 'fn main() { sleep_ms("x") }'
check_diff $TMPD/ache-reject.ache
reject "sleep_ms is void" 'fn main() { print(sleep_ms(0)) }'
check_diff $TMPD/ache-reject.ache
reject "monotonic_ms redefinition" 'fn monotonic_ms() -> int { return 0 } fn main() { }'
check_diff $TMPD/ache-reject.ache
# abs/min/max are polymorphic over int and float: the result type is
# the argument type, float NaN propagates, abs(INT64_MIN) traps
# instead of wrapping, and abs(-0.0) is +0.0.
printf 'fn main() { print(abs(-7)) print(abs(7)) print(abs(-2.5)) print(abs(-0.0)) print(min(3, 9)) print(max(3, 9)) print(min(2.5, 1.5)) print(max(2.5, 1.5)) let nan = 0.0 / 0.0 print(min(nan, 1.0) != min(nan, 1.0)) print(max(1.0, nan) != max(1.0, nan)) print(abs(nan) != abs(nan)) }\n' > $TMPD/ache-absminmax.ache
./seed/ache emit-c $TMPD/ache-absminmax.ache > $TMPD/ache-absminmax.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-absminmax $TMPD/ache-absminmax.c
out=$($TMPD/ache-absminmax) || { echo "FAIL abs/min/max (rc=$?)"; exit 1; }
[ "$out" = "7
7
2.5
0
3
9
1.5
2.5
1
1
1" ] || { echo "FAIL abs/min/max"; $TMPD/ache-absminmax; exit 1; }
check_diff $TMPD/ache-absminmax.ache
emit_diff $TMPD/ache-absminmax.ache
# float min/max keep the signed zero: -0.0 is the minimum and 0.0
# the maximum of the two zeros, in either argument order
printf 'fn main() { print(str_float(min(-0.0, 0.0))) print(str_float(min(0.0, -0.0))) print(str_float(max(-0.0, 0.0))) print(str_float(max(0.0, -0.0))) print(str_float(min(-0.0, -0.0))) print(str_float(max(0.0, 0.0))) }\n' > $TMPD/ache-minmaxzero.ache
./seed/ache emit-c $TMPD/ache-minmaxzero.ache > $TMPD/ache-minmaxzero.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-minmaxzero $TMPD/ache-minmaxzero.c
out=$($TMPD/ache-minmaxzero) || { echo "FAIL min/max signed zero (rc=$?)"; exit 1; }
[ "$out" = "-0.0
-0.0
0.0
0.0
-0.0
0.0" ] || { echo "FAIL min/max signed zero"; $TMPD/ache-minmaxzero; exit 1; }
check_diff $TMPD/ache-minmaxzero.ache
emit_diff $TMPD/ache-minmaxzero.ache
printf 'fn main() { print(abs(-9223372036854775807 - 1)) }\n' > $TMPD/ache-absmin.ache
./seed/ache emit-c $TMPD/ache-absmin.ache > $TMPD/ache-absmin.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-absmin $TMPD/ache-absmin.c
rc=0; $TMPD/ache-absmin > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL abs INT64_MIN rc=$rc"; exit 1; }
reject "abs string" 'fn main() { print(abs("x")) }'
check_diff $TMPD/ache-reject.ache
reject "abs arity" 'fn main() { print(abs(1, 2)) }'
check_diff $TMPD/ache-reject.ache
reject "min mixed types" 'fn main() { print(min(1, 2.0)) }'
check_diff $TMPD/ache-reject.ache
reject "max string" 'fn main() { print(max("a", "b")) }'
check_diff $TMPD/ache-reject.ache
reject "abs redefinition" 'fn abs(x: int) -> int { return x } fn main() { }'
check_diff $TMPD/ache-reject.ache
# sort_strings sorts a string array in place in byte order;
# reverse reverses either array kind in place. Both need a mutable
# place, like sort.
printf 'fn main() { let mut ws = ["pear", "Apple", "apple", "pear", ""] sort_strings(ws) print(join(ws, "|")) let mut one = ["x"] sort_strings(one) print(join(one, "|")) let mut xs = [1, 2, 3, 4] reverse(xs) print(xs[0]) print(xs[3]) let mut ys = [1, 2, 3] reverse(ys) print(ys[0]) print(ys[1]) print(ys[2]) reverse(ws) print(join(ws, "|")) }\n' > $TMPD/ache-sortrev.ache
./seed/ache emit-c $TMPD/ache-sortrev.ache > $TMPD/ache-sortrev.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-sortrev $TMPD/ache-sortrev.c
out=$($TMPD/ache-sortrev) || { echo "FAIL sort_strings/reverse (rc=$?)"; exit 1; }
[ "$out" = "|Apple|apple|pear|pear
x
4
1
3
2
1
pear|pear|apple|Apple|" ] || { echo "FAIL sort_strings/reverse"; $TMPD/ache-sortrev; exit 1; }
check_diff $TMPD/ache-sortrev.ache
emit_diff $TMPD/ache-sortrev.ache
reject "sort_strings int array" 'fn main() { let mut xs = [2, 1] sort_strings(xs) }'
check_diff $TMPD/ache-reject.ache
reject "sort_strings immutable" 'fn main() { let ws = ["b", "a"] sort_strings(ws) }'
check_diff $TMPD/ache-reject.ache
reject "reverse immutable" 'fn main() { let xs = [1, 2] reverse(xs) }'
check_diff $TMPD/ache-reject.ache
reject "reverse string" 'fn main() { let mut s = "ab" reverse(s) }'
check_diff $TMPD/ache-reject.ache
reject "reverse is void" 'fn main() { let mut xs = [1] print(reverse(xs)) }'
check_diff $TMPD/ache-reject.ache
reject "sort_strings redefinition" 'fn sort_strings(xs: int) { } fn main() { }'
check_diff $TMPD/ache-reject.ache
# pop removes and returns the last element of either array kind;
# the element type follows the array, and an empty array traps
# like an out-of-bounds index. It needs a mutable place, like push.
printf 'fn main() { let mut xs = [1, 2, 3] print(pop(xs)) print(len(xs)) print(pop(xs) + pop(xs)) push(xs, 9) print(pop(xs)) let mut ws = ["a", "b"] print(pop(ws)) print(join(ws, "|")) let mut one = [7] print(pop(one)) print(len(one)) }\n' > $TMPD/ache-pop.ache
./seed/ache emit-c $TMPD/ache-pop.ache > $TMPD/ache-pop.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-pop $TMPD/ache-pop.c
out=$($TMPD/ache-pop) || { echo "FAIL pop (rc=$?)"; exit 1; }
[ "$out" = "3
2
3
9
b
a
7
0" ] || { echo "FAIL pop"; $TMPD/ache-pop; exit 1; }
check_diff $TMPD/ache-pop.ache
emit_diff $TMPD/ache-pop.ache
printf 'fn main() { let mut xs = [1] print(pop(xs)) print(pop(xs)) }\n' > $TMPD/ache-pop-empty.ache
./seed/ache emit-c $TMPD/ache-pop-empty.ache > $TMPD/ache-pop-empty.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-pop-empty $TMPD/ache-pop-empty.c
expect_fail 1 "pop empty ran" $TMPD/ache-pop-empty > /dev/null 2> $TMPD/ache-pop-empty.err
grep -q "pop from empty array" $TMPD/ache-pop-empty.err || { echo "FAIL pop empty message"; exit 1; }
emit_diff $TMPD/ache-pop-empty.ache
reject "pop immutable" 'fn main() { let xs = [1, 2] print(pop(xs)) }'
check_diff $TMPD/ache-reject.ache
reject "pop string" 'fn main() { let mut s = "ab" print(pop(s)) }'
check_diff $TMPD/ache-reject.ache
reject "pop arity" 'fn main() { let mut xs = [1] print(pop(xs, xs)) }'
check_diff $TMPD/ache-reject.ache
reject "pop redefinition" 'fn pop(xs: int) -> int { return xs } fn main() { }'
check_diff $TMPD/ache-reject.ache
# remove_at removes and returns element i of either array kind,
# shifting the tail left; the element type follows the array and
# an out-of-bounds index traps like a plain index. Mutable only.
printf 'fn main() { let mut xs = [10, 20, 30, 40] print(remove_at(xs, 1)) print(len(xs)) print(xs[0] + xs[1] + xs[2]) print(remove_at(xs, 0)) print(remove_at(xs, len(xs) - 1)) print(len(xs)) let mut ws = ["a", "b", "c"] print(remove_at(ws, 2)) print(join(ws, "|")) let mut ys = [1, 2, 3] print(remove_at(ys, pop(ys) - 3)) print(len(ys)) }\n' > $TMPD/ache-remove-at.ache
./seed/ache emit-c $TMPD/ache-remove-at.ache > $TMPD/ache-remove-at.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-remove-at $TMPD/ache-remove-at.c
out=$($TMPD/ache-remove-at) || { echo "FAIL remove_at (rc=$?)"; exit 1; }
[ "$out" = "20
3
80
10
40
1
c
a|b
1
1" ] || { echo "FAIL remove_at"; $TMPD/ache-remove-at; exit 1; }
check_diff $TMPD/ache-remove-at.ache
emit_diff $TMPD/ache-remove-at.ache
printf 'fn main() { let mut xs = [1, 2] print(remove_at(xs, 2)) }\n' > $TMPD/ache-remove-at-oob.ache
./seed/ache emit-c $TMPD/ache-remove-at-oob.ache > $TMPD/ache-remove-at-oob.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-remove-at-oob $TMPD/ache-remove-at-oob.c
expect_fail 1 "remove_at oob ran" $TMPD/ache-remove-at-oob > /dev/null 2> $TMPD/ache-remove-at-oob.err
grep -q "index out of bounds: 2 (len 2)" $TMPD/ache-remove-at-oob.err || { echo "FAIL remove_at oob message"; exit 1; }
emit_diff $TMPD/ache-remove-at-oob.ache
printf 'fn main() { let mut xs = [1, 2] print(remove_at(xs, 0 - 1)) }\n' > $TMPD/ache-remove-at-neg.ache
./seed/ache emit-c $TMPD/ache-remove-at-neg.ache > $TMPD/ache-remove-at-neg.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-remove-at-neg $TMPD/ache-remove-at-neg.c
expect_fail 1 "remove_at negative ran" $TMPD/ache-remove-at-neg > /dev/null 2>&1
emit_diff $TMPD/ache-remove-at-neg.ache
reject "remove_at immutable" 'fn main() { let xs = [1, 2] print(remove_at(xs, 0)) }'
check_diff $TMPD/ache-reject.ache
reject "remove_at string" 'fn main() { let mut s = "ab" print(remove_at(s, 0)) }'
check_diff $TMPD/ache-reject.ache
reject "remove_at index type" 'fn main() { let mut xs = [1] print(remove_at(xs, "0")) }'
check_diff $TMPD/ache-reject.ache
reject "remove_at arity" 'fn main() { let mut xs = [1] print(remove_at(xs)) }'
check_diff $TMPD/ache-reject.ache
reject "remove_at redefinition" 'fn remove_at(xs: int, i: int) -> int { return i } fn main() { }'
check_diff $TMPD/ache-reject.ache
# insert puts a value at index i (0..len) in either array kind,
# shifting the tail right and growing past capacity; i == len
# appends and anything past it traps. Mutable place, like push.
printf 'fn main() { let mut xs = [10, 30] insert(xs, 1, 20) insert(xs, 0, 0) insert(xs, len(xs), 40) print(len(xs)) print(xs[0] + xs[1] + xs[2] + xs[3] + xs[4]) let mut ys = [1] let mut i = 0 while i < 20 { insert(ys, 0, i) i = i + 1 } print(len(ys)) print(ys[0]) print(ys[20]) let mut ws = ["a", "c"] insert(ws, 1, "b") print(join(ws, "|")) let mut zs = [5, 6, 7] insert(zs, 1, pop(zs)) print(zs[0] + zs[1] + zs[2]) print(len(zs)) }\n' > $TMPD/ache-insert.ache
./seed/ache emit-c $TMPD/ache-insert.ache > $TMPD/ache-insert.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-insert $TMPD/ache-insert.c
out=$($TMPD/ache-insert) || { echo "FAIL insert (rc=$?)"; exit 1; }
[ "$out" = "5
100
21
19
1
a|b|c
18
3" ] || { echo "FAIL insert"; $TMPD/ache-insert; exit 1; }
check_diff $TMPD/ache-insert.ache
emit_diff $TMPD/ache-insert.ache
printf 'fn main() { let mut xs = [1, 2] insert(xs, 3, 9) }\n' > $TMPD/ache-insert-oob.ache
./seed/ache emit-c $TMPD/ache-insert-oob.ache > $TMPD/ache-insert-oob.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-insert-oob $TMPD/ache-insert-oob.c
expect_fail 1 "insert oob ran" $TMPD/ache-insert-oob > /dev/null 2> $TMPD/ache-insert-oob.err
grep -q "index out of bounds: 3 (len 2)" $TMPD/ache-insert-oob.err || { echo "FAIL insert oob message"; exit 1; }
emit_diff $TMPD/ache-insert-oob.ache
printf 'fn main() { let mut xs = [1, 2] insert(xs, 0 - 1, 9) }\n' > $TMPD/ache-insert-neg.ache
./seed/ache emit-c $TMPD/ache-insert-neg.ache > $TMPD/ache-insert-neg.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-insert-neg $TMPD/ache-insert-neg.c
expect_fail 1 "insert negative ran" $TMPD/ache-insert-neg > /dev/null 2>&1
emit_diff $TMPD/ache-insert-neg.ache
# A huge constant index must still compile -Werror clean and trap
# at run time, not fail the C compile (gcc alloc-size analysis).
printf 'fn main() { let mut xs = [1] insert(xs, 9223372036854775807, 9) }\n' > $TMPD/ache-insert-huge.ache
./seed/ache emit-c $TMPD/ache-insert-huge.ache > $TMPD/ache-insert-huge.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-insert-huge $TMPD/ache-insert-huge.c
expect_fail 1 "insert huge ran" $TMPD/ache-insert-huge > /dev/null 2> $TMPD/ache-insert-huge.err
grep -q "index out of bounds: 9223372036854775807 (len 1)" $TMPD/ache-insert-huge.err || { echo "FAIL insert huge message"; exit 1; }
emit_diff $TMPD/ache-insert-huge.ache
reject "insert immutable" 'fn main() { let xs = [1, 2] insert(xs, 0, 9) }'
check_diff $TMPD/ache-reject.ache
reject "insert string" 'fn main() { let mut s = "ab" insert(s, 0, 9) }'
check_diff $TMPD/ache-reject.ache
reject "insert index type" 'fn main() { let mut xs = [1] insert(xs, "0", 9) }'
check_diff $TMPD/ache-reject.ache
reject "insert value type" 'fn main() { let mut xs = [1] insert(xs, 0, "9") }'
check_diff $TMPD/ache-reject.ache
reject "insert string value type" 'fn main() { let mut ws = ["a"] insert(ws, 0, 9) }'
check_diff $TMPD/ache-reject.ache
reject "insert arity" 'fn main() { let mut xs = [1] insert(xs, 0) }'
check_diff $TMPD/ache-reject.ache
reject "insert is void" 'fn main() { let mut xs = [1] print(insert(xs, 0, 9)) }'
check_diff $TMPD/ache-reject.ache
reject "insert redefinition" 'fn insert(xs: int, i: int, v: int) { } fn main() { }'
check_diff $TMPD/ache-reject.ache
# clear empties either array kind but keeps it usable; the
# capacity stays, so refilling a reused buffer does not regrow.
printf 'fn main() { let mut xs = [1, 2, 3] clear(xs) print(len(xs)) push(xs, 9) print(xs[0]) clear(xs) clear(xs) print(len(xs)) let mut ws = ["a", "b"] clear(ws) print(len(ws)) push(ws, "z") print(join(ws, "|")) }\n' > $TMPD/ache-clear.ache
./seed/ache emit-c $TMPD/ache-clear.ache > $TMPD/ache-clear.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-clear $TMPD/ache-clear.c
out=$($TMPD/ache-clear) || { echo "FAIL clear (rc=$?)"; exit 1; }
[ "$out" = "0
9
0
0
z" ] || { echo "FAIL clear"; $TMPD/ache-clear; exit 1; }
check_diff $TMPD/ache-clear.ache
emit_diff $TMPD/ache-clear.ache
reject "clear immutable" 'fn main() { let xs = [1, 2] clear(xs) }'
check_diff $TMPD/ache-reject.ache
reject "clear string" 'fn main() { let mut s = "ab" clear(s) }'
check_diff $TMPD/ache-reject.ache
reject "clear arity" 'fn main() { let mut xs = [1] clear(xs, xs) }'
check_diff $TMPD/ache-reject.ache
reject "clear is void" 'fn main() { let mut xs = [1] print(clear(xs)) }'
check_diff $TMPD/ache-reject.ache
reject "clear redefinition" 'fn clear(xs: int) { } fn main() { }'
check_diff $TMPD/ache-reject.ache
# truncate drops the tail past n in either array kind, keeping
# the array usable; n outside 0..len traps. Mutable place.
printf 'fn main() { let mut xs = [1, 2, 3, 4] truncate(xs, 2) print(len(xs)) print(xs[0] + xs[1]) truncate(xs, 2) print(len(xs)) push(xs, 9) print(xs[2]) truncate(xs, 0) print(len(xs)) let mut ws = ["a", "b", "c"] truncate(ws, 1) print(join(ws, "|")) let mut zs = [5, 6, 7] truncate(zs, pop(zs) - 5) print(len(zs)) print(zs[0] + zs[1]) }\n' > $TMPD/ache-truncate.ache
./seed/ache emit-c $TMPD/ache-truncate.ache > $TMPD/ache-truncate.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-truncate $TMPD/ache-truncate.c
out=$($TMPD/ache-truncate) || { echo "FAIL truncate (rc=$?)"; exit 1; }
[ "$out" = "2
3
2
9
0
a
2
11" ] || { echo "FAIL truncate"; $TMPD/ache-truncate; exit 1; }
check_diff $TMPD/ache-truncate.ache
emit_diff $TMPD/ache-truncate.ache
printf 'fn main() { let mut xs = [1, 2] truncate(xs, 3) }\n' > $TMPD/ache-truncate-oob.ache
./seed/ache emit-c $TMPD/ache-truncate-oob.ache > $TMPD/ache-truncate-oob.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-truncate-oob $TMPD/ache-truncate-oob.c
expect_fail 1 "truncate oob ran" $TMPD/ache-truncate-oob > /dev/null 2> $TMPD/ache-truncate-oob.err
grep -q "truncate out of bounds: 3 (len 2)" $TMPD/ache-truncate-oob.err || { echo "FAIL truncate oob message"; exit 1; }
emit_diff $TMPD/ache-truncate-oob.ache
printf 'fn main() { let mut xs = [1, 2] truncate(xs, 0 - 1) }\n' > $TMPD/ache-truncate-neg.ache
./seed/ache emit-c $TMPD/ache-truncate-neg.ache > $TMPD/ache-truncate-neg.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-truncate-neg $TMPD/ache-truncate-neg.c
expect_fail 1 "truncate negative ran" $TMPD/ache-truncate-neg > /dev/null 2>&1
emit_diff $TMPD/ache-truncate-neg.ache
reject "truncate immutable" 'fn main() { let xs = [1, 2] truncate(xs, 1) }'
check_diff $TMPD/ache-reject.ache
reject "truncate string" 'fn main() { let mut s = "ab" truncate(s, 1) }'
check_diff $TMPD/ache-reject.ache
reject "truncate length type" 'fn main() { let mut xs = [1] truncate(xs, "1") }'
check_diff $TMPD/ache-reject.ache
reject "truncate arity" 'fn main() { let mut xs = [1] truncate(xs) }'
check_diff $TMPD/ache-reject.ache
reject "truncate is void" 'fn main() { let mut xs = [1] print(truncate(xs, 0)) }'
check_diff $TMPD/ache-reject.ache
reject "truncate redefinition" 'fn truncate(xs: int, n: int) { } fn main() { }'
check_diff $TMPD/ache-reject.ache
# swap exchanges two elements of either array kind; either
# index outside 0..len traps and i == j is a no-op. Mutable place.
printf 'fn main() { let mut xs = [10, 20, 30] swap(xs, 0, 2) print(xs[0]) print(xs[2]) swap(xs, 1, 1) print(xs[1]) let mut ws = ["a", "b", "c"] swap(ws, 0, 1) print(join(ws, "|")) let mut zs = [10, 20, 30, 40] swap(zs, 0, pop(zs) - 38) print(zs[0]) print(zs[2]) print(len(zs)) }\n' > $TMPD/ache-swap.ache
./seed/ache emit-c $TMPD/ache-swap.ache > $TMPD/ache-swap.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-swap $TMPD/ache-swap.c
out=$($TMPD/ache-swap) || { echo "FAIL swap (rc=$?)"; exit 1; }
[ "$out" = "30
10
20
b|a|c
30
10
3" ] || { echo "FAIL swap"; $TMPD/ache-swap; exit 1; }
check_diff $TMPD/ache-swap.ache
emit_diff $TMPD/ache-swap.ache
printf 'fn main() { let mut xs = [1, 2] swap(xs, 0, 2) }\n' > $TMPD/ache-swap-oob.ache
./seed/ache emit-c $TMPD/ache-swap-oob.ache > $TMPD/ache-swap-oob.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-swap-oob $TMPD/ache-swap-oob.c
expect_fail 1 "swap oob ran" $TMPD/ache-swap-oob > /dev/null 2> $TMPD/ache-swap-oob.err
grep -q "index out of bounds: 2 (len 2)" $TMPD/ache-swap-oob.err || { echo "FAIL swap oob message"; exit 1; }
emit_diff $TMPD/ache-swap-oob.ache
printf 'fn main() { let mut xs = [1, 2] swap(xs, 0 - 1, 1) }\n' > $TMPD/ache-swap-neg.ache
./seed/ache emit-c $TMPD/ache-swap-neg.ache > $TMPD/ache-swap-neg.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-swap-neg $TMPD/ache-swap-neg.c
expect_fail 1 "swap negative ran" $TMPD/ache-swap-neg > /dev/null 2>&1
emit_diff $TMPD/ache-swap-neg.ache
reject "swap immutable" 'fn main() { let xs = [1, 2] swap(xs, 0, 1) }'
check_diff $TMPD/ache-reject.ache
reject "swap string" 'fn main() { let mut s = "ab" swap(s, 0, 1) }'
check_diff $TMPD/ache-reject.ache
reject "swap index type" 'fn main() { let mut xs = [1] swap(xs, 0, "1") }'
check_diff $TMPD/ache-reject.ache
reject "swap arity" 'fn main() { let mut xs = [1] swap(xs, 0) }'
check_diff $TMPD/ache-reject.ache
reject "swap is void" 'fn main() { let mut xs = [1] print(swap(xs, 0, 0)) }'
check_diff $TMPD/ache-reject.ache
reject "swap redefinition" 'fn swap(xs: int, i: int, j: int) { } fn main() { }'
check_diff $TMPD/ache-reject.ache
# top-level symbol lookup is hash-indexed, not a scan per reference:
# 4000 functions called in reverse definition order (the worst case
# for a linear scan) check and emit well inside the timeout, and a
# duplicate hiding at the end is still caught
awk 'BEGIN { for (i = 0; i < 4000; i++) printf "fn f%d(x: int) -> int { return x + %d }\n", i, i;
             print "fn main() {";
             for (i = 3999; i >= 0; i--) printf "print(f%d(1))\n", i;
             print "}" }' > $TMPD/ache-manyfns.ache
$TO ./seed/ache check $TMPD/ache-manyfns.ache > /dev/null
$TO ./seed/ache emit-c $TMPD/ache-manyfns.ache > /dev/null
{ cat $TMPD/ache-manyfns.ache; echo 'fn f0(x: int) -> int { return x }'; } > $TMPD/ache-manyfns-dup.ache
rc=0; ./seed/ache check $TMPD/ache-manyfns-dup.ache > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL duplicate fn among many rc=$rc"; exit 1; }
check_diff $TMPD/ache-manyfns.ache
emit_diff $TMPD/ache-manyfns.ache
# globals are looked up in the index, not copied into every scope:
# 4000 globals referenced in reverse order stay fast, and a local
# shadowing a global (then the global again after the block) works
awk 'BEGIN { for (i = 0; i < 4000; i++) printf "let g%d = %d\n", i, i;
             print "fn main() {";
             for (i = 3999; i >= 0; i--) printf "print(g%d)\n", i;
             print "}" }' > $TMPD/ache-manyglobals.ache
$TO ./seed/ache check $TMPD/ache-manyglobals.ache > /dev/null
$TO ./seed/ache emit-c $TMPD/ache-manyglobals.ache > /dev/null
check_diff $TMPD/ache-manyglobals.ache
emit_diff $TMPD/ache-manyglobals.ache
# local lookup is hash-indexed, not a backwards scope scan per
# reference: 20000 locals referenced in declaration order (the
# worst case for a scan, which quadruples per doubling) check and
# emit well inside the timeout
awk 'BEGIN { print "fn main() {";
             for (i = 0; i < 20000; i++) printf "let v%d = %d\n", i, i;
             for (i = 0; i < 20000; i++) printf "print(v%d)\n", i;
             print "}" }' > $TMPD/ache-manylocals.ache
$TO ./seed/ache check $TMPD/ache-manylocals.ache > /dev/null
$TO ./seed/ache emit-c $TMPD/ache-manylocals.ache > /dev/null
check_diff $TMPD/ache-manylocals.ache
emit_diff $TMPD/ache-manylocals.ache
# duplicate parameters are a hash set, not a rescan of the previous
# parameters per parameter: 20000 parameters stay fast, and a
# duplicate hiding at the end is still caught
awk 'BEGIN { printf "fn f(";
             for (i = 0; i < 20000; i++) printf "%sp%d: int", (i ? ", " : ""), i;
             print ") -> int { return p0 }";
             print "fn main() { print(1) }" }' > $TMPD/ache-manyparams.ache
$TO ./seed/ache check $TMPD/ache-manyparams.ache > /dev/null
check_diff $TMPD/ache-manyparams.ache
awk 'BEGIN { printf "fn f(";
             for (i = 0; i < 20000; i++) printf "%sp%d: int", (i ? ", " : ""), i;
             print ", p0: int) -> int { return p0 }";
             print "fn main() { print(1) }" }' > $TMPD/ache-manyparams-dup.ache
rc=0; ./seed/ache check $TMPD/ache-manyparams-dup.ache > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL duplicate param among many rc=$rc"; exit 1; }
check_diff $TMPD/ache-manyparams-dup.ache
# a match arm spelled with 200k leading zeros must not send the
# self-hosted pattern_key quadratic (chr-by-chr concat retained
# every prefix and never finished); it still duplicates 1
{ printf 'fn main() { print(match 1 { '; head -c 200000 /dev/zero | tr '\0' '0'; printf '1 => 1, _ => 0 }) }\n'; } > $TMPD/ache-patzeros.ache
check_diff $TMPD/ache-patzeros.ache
emit_diff $TMPD/ache-patzeros.ache
{ printf 'fn main() { print(match 1 { '; head -c 200000 /dev/zero | tr '\0' '0'; printf '1 => 1, 1 => 2, _ => 0 }) }\n'; } > $TMPD/ache-patzeros-dup.ache
rc=0; ./seed/ache check $TMPD/ache-patzeros-dup.ache > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL duplicate leading-zero arm rc=$rc"; exit 1; }
check_diff $TMPD/ache-patzeros-dup.ache
# long numeric literals emit in bulk, not chr by chr: 200k float
# zeros and 200k hex leading zeros stay well inside the timeout
{ printf 'fn main() { print(1.'; head -c 200000 /dev/zero | tr '\0' '0'; printf ') }\n'; } > $TMPD/ache-floatzeros.ache
emit_diff $TMPD/ache-floatzeros.ache
{ printf 'fn main() { print(0x'; head -c 200000 /dev/zero | tr '\0' '0'; printf '1) }\n'; } > $TMPD/ache-hexzeros.ache
emit_diff $TMPD/ache-hexzeros.ache
printf 'struct P { x: int }\nlet mut counter = 1\nlet p = P(7)\nlet doubled = counter + p.x\nfn bump() -> int { counter += 1 return counter }\nfn main() { print(doubled) print(bump()) let counter = 100 print(counter) if true { let p = P(9) print(p.x) } print(p.x) print(counter) }\n' > $TMPD/ache-globalshadow.ache
./seed/ache emit-c $TMPD/ache-globalshadow.ache > $TMPD/ache-globalshadow.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-globalshadow $TMPD/ache-globalshadow.c
out=$($TMPD/ache-globalshadow) || { echo "FAIL global shadowing (rc=$?)"; exit 1; }
[ "$out" = "8
2
100
9
7
100" ] || { echo "FAIL global shadowing"; exit 1; }
check_diff $TMPD/ache-globalshadow.ache
emit_diff $TMPD/ache-globalshadow.ache
# ends_with completes the string predicate trio; an empty suffix
# matches, a longer suffix does not, comparison is case-sensitive.
# replace is non-overlapping left to right; an empty needle is a
# no-op, deleting and growing replacements both work
printf 'fn main() { print(ends_with("hello.ache", ".ache")) print(ends_with("hello", "")) print(ends_with("hi", "hello")) print(ends_with("hello", "hello")) print(ends_with("", "")) print(ends_with("Hello", "hello")) print(replace("aaa", "aa", "b")) print(replace("abc", "", "x")) print(replace("abc", "z", "x")) print(replace("a-b-c", "-", "")) print(replace("aaa", "a", "bb")) print(len(replace("hello world", "o", "0"))) print(replace("abab", "ab", "ba")) }\n' > $TMPD/ache-strpred.ache
./seed/ache emit-c $TMPD/ache-strpred.ache > $TMPD/ache-strpred.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-strpred $TMPD/ache-strpred.c
out=$($TMPD/ache-strpred) || { echo "FAIL ends_with/replace (rc=$?)"; exit 1; }
[ "$out" = "1
1
0
1
1
0
ba
abc
abc
abc
bbbbbb
11
baba" ] || { echo "FAIL ends_with/replace"; exit 1; }
check_diff $TMPD/ache-strpred.ache
emit_diff $TMPD/ache-strpred.ache
reject "ends_with arity" 'fn main() { print(ends_with("a")) }'
check_diff $TMPD/ache-reject.ache
reject "ends_with int arg" 'fn main() { print(ends_with("a", 1)) }'
check_diff $TMPD/ache-reject.ache
reject "ends_with redefinition" 'fn ends_with(a: string, b: string) -> bool { return true } fn main() { }'
check_diff $TMPD/ache-reject.ache
reject "replace arity" 'fn main() { print(replace("a", "b")) }'
check_diff $TMPD/ache-reject.ache
reject "replace int arg" 'fn main() { print(replace("a", "b", 1)) }'
check_diff $TMPD/ache-reject.ache
reject "replace redefinition" 'fn replace(a: string, b: string, c: string) -> string { return a } fn main() { }'
check_diff $TMPD/ache-reject.ache
# index_of: byte index of the first hit (consistent with byte_at
# and slice), -1 when absent, 0 for an empty needle like contains
printf 'fn main() { print(index_of("hello world", "world")) print(index_of("hello", "z")) print(index_of("hello", "")) print(index_of("", "")) print(index_of("", "a")) print(index_of("aaa", "aa")) print(index_of("abcabc", "bc")) print(index_of("hello", "hello!")) print(slice("hello world", index_of("hello world", "world"), 11)) }\n' > $TMPD/ache-indexof.ache
./seed/ache emit-c $TMPD/ache-indexof.ache > $TMPD/ache-indexof.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-indexof $TMPD/ache-indexof.c
out=$($TMPD/ache-indexof) || { echo "FAIL index_of (rc=$?)"; exit 1; }
[ "$out" = "6
-1
0
0
-1
0
1
-1
world" ] || { echo "FAIL index_of"; exit 1; }
check_diff $TMPD/ache-indexof.ache
emit_diff $TMPD/ache-indexof.ache
reject "index_of arity" 'fn main() { print(index_of("a")) }'
check_diff $TMPD/ache-reject.ache
reject "index_of int arg" 'fn main() { print(index_of("a", 1)) }'
check_diff $TMPD/ache-reject.ache
reject "index_of redefinition" 'fn index_of(a: string, b: string) -> int { return 0 } fn main() { }'
check_diff $TMPD/ache-reject.ache
# last_index_of: byte index of the last hit, -1 when absent or the
# needle is longer than the string, len(s) for an empty needle
# (mirroring index_of at 0); overlapping hits count
printf 'fn main() { print(last_index_of("hello world hello", "hello")) print(last_index_of("hello", "z")) print(last_index_of("hello", "")) print(last_index_of("", "")) print(last_index_of("", "a")) print(last_index_of("aaa", "aa")) print(last_index_of("abcabc", "bc")) print(last_index_of("hello", "hello!")) print(last_index_of("/a/b/c", "/")) print(slice("/a/b/c", last_index_of("/a/b/c", "/") + 1, 6)) }\n' > $TMPD/ache-lastindexof.ache
./seed/ache emit-c $TMPD/ache-lastindexof.ache > $TMPD/ache-lastindexof.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-lastindexof $TMPD/ache-lastindexof.c
out=$($TMPD/ache-lastindexof) || { echo "FAIL last_index_of (rc=$?)"; exit 1; }
[ "$out" = "12
-1
5
0
-1
1
4
-1
4
c" ] || { echo "FAIL last_index_of"; exit 1; }
check_diff $TMPD/ache-lastindexof.ache
emit_diff $TMPD/ache-lastindexof.ache
reject "last_index_of arity" 'fn main() { print(last_index_of("a")) }'
check_diff $TMPD/ache-reject.ache
reject "last_index_of int arg" 'fn main() { print(last_index_of("a", 1)) }'
check_diff $TMPD/ache-reject.ache
reject "last_index_of redefinition" 'fn last_index_of(a: string, b: string) -> int { return 0 } fn main() { }'
check_diff $TMPD/ache-reject.ache
# index_of_from: first hit at or after start, -1 when absent;
# an empty needle matches at start (mirroring index_of at 0),
# and start at len(s) is valid while past it traps like slice
printf 'fn main() { print(index_of_from("abcabc", "bc", 0)) print(index_of_from("abcabc", "bc", 2)) print(index_of_from("abcabc", "bc", 5)) print(index_of_from("hello", "", 3)) print(index_of_from("hello", "", 5)) print(index_of_from("hello", "o", 5)) print(index_of_from("", "", 0)) print(index_of_from("aaa", "aa", 1)) print(index_of_from("aaa", "aa", 2)) }\n' > $TMPD/ache-indexfrom.ache
./seed/ache emit-c $TMPD/ache-indexfrom.ache > $TMPD/ache-indexfrom.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-indexfrom $TMPD/ache-indexfrom.c
out=$($TMPD/ache-indexfrom) || { echo "FAIL index_of_from (rc=$?)"; exit 1; }
[ "$out" = "1
4
-1
3
5
-1
0
1
-1" ] || { echo "FAIL index_of_from"; exit 1; }
check_diff $TMPD/ache-indexfrom.ache
emit_diff $TMPD/ache-indexfrom.ache
printf 'fn main() { print(index_of_from("hello", "l", len("hello") + 1)) }\n' > $TMPD/ache-indexfrom-oob.ache
./seed/ache emit-c $TMPD/ache-indexfrom-oob.ache > $TMPD/ache-indexfrom-oob.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-indexfrom-oob $TMPD/ache-indexfrom-oob.c
expect_fail 1 "index_of_from past end ran" $TMPD/ache-indexfrom-oob > /dev/null 2> $TMPD/ache-indexfrom-oob.err
grep -q "index_of_from out of bounds" $TMPD/ache-indexfrom-oob.err || { echo "FAIL index_of_from past end message"; exit 1; }
emit_diff $TMPD/ache-indexfrom-oob.ache
printf 'fn main() { print(index_of_from("hello", "l", 0 - len("hello"))) }\n' > $TMPD/ache-indexfrom-neg.ache
./seed/ache emit-c $TMPD/ache-indexfrom-neg.ache > $TMPD/ache-indexfrom-neg.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-indexfrom-neg $TMPD/ache-indexfrom-neg.c
expect_fail 1 "index_of_from negative ran" $TMPD/ache-indexfrom-neg > /dev/null 2> $TMPD/ache-indexfrom-neg.err
grep -q "index_of_from out of bounds" $TMPD/ache-indexfrom-neg.err || { echo "FAIL index_of_from negative message"; exit 1; }
emit_diff $TMPD/ache-indexfrom-neg.ache
reject "index_of_from arity" 'fn main() { print(index_of_from("a", "b")) }'
check_diff $TMPD/ache-reject.ache
reject "index_of_from int arg" 'fn main() { print(index_of_from("a", 1, 0)) }'
check_diff $TMPD/ache-reject.ache
reject "index_of_from string start" 'fn main() { print(index_of_from("a", "b", "c")) }'
check_diff $TMPD/ache-reject.ache
reject "index_of_from redefinition" 'fn index_of_from(a: string, b: string, c: int) -> int { return 0 } fn main() { }'
check_diff $TMPD/ache-reject.ache
# repetitive text must stay linear (KMP): rescanning from every
# start compares ~10^12 bytes here and blows the timeout
printf 'fn main() { let s = repeat("a", 4000000) print(last_index_of(s, repeat("a", 2000000) + "b")) print(last_index_of(s, repeat("a", 2000000))) }\n' > $TMPD/ache-lio-big.ache
./seed/ache emit-c $TMPD/ache-lio-big.ache > $TMPD/ache-lio-big.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-lio-big $TMPD/ache-lio-big.c
out=$($TO $TMPD/ache-lio-big) || { echo "FAIL last_index_of repetitive (rc=$?)"; exit 1; }
[ "$out" = "-1
2000000" ] || { echo "FAIL last_index_of repetitive"; exit 1; }
# the memchr skip between partial matches: a first byte that never
# occurs, one that stops occurring after the last hit, and partial
# matches that fall back to j == 0 mid-scan
printf 'fn main() { print(last_index_of("hello world", "zebra")) print(last_index_of("abcxxxxxx", "abc")) print(last_index_of("ababa", "aba")) print(last_index_of("aaaaabaaaaa", "aaab")) print(last_index_of("xyz", "y")) }\n' > $TMPD/ache-lio-skip.ache
./seed/ache emit-c $TMPD/ache-lio-skip.ache > $TMPD/ache-lio-skip.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-lio-skip $TMPD/ache-lio-skip.c
out=$($TMPD/ache-lio-skip) || { echo "FAIL last_index_of skip (rc=$?)"; exit 1; }
[ "$out" = "-1
0
2
2
1" ] || { echo "FAIL last_index_of skip"; $TMPD/ache-lio-skip; exit 1; }
emit_diff $TMPD/ache-lio-skip.ache
# count: non-overlapping occurrences left to right (like replace);
# an empty needle matches at every position, len(s) + 1 in all,
# mirroring index_of at 0 and last_index_of at len(s)
printf 'fn main() { print(count("hello world hello", "hello")) print(count("aaaa", "aa")) print(count("aaa", "aa")) print(count("hello", "z")) print(count("hello", "")) print(count("", "")) print(count("", "a")) print(count("abcabcabc", "abc")) print(count("a,b,c", ",")) }\n' > $TMPD/ache-count.ache
./seed/ache emit-c $TMPD/ache-count.ache > $TMPD/ache-count.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-count $TMPD/ache-count.c
out=$($TMPD/ache-count) || { echo "FAIL count (rc=$?)"; exit 1; }
[ "$out" = "2
2
1
0
6
1
0
3
2" ] || { echo "FAIL count"; exit 1; }
check_diff $TMPD/ache-count.ache
emit_diff $TMPD/ache-count.ache
reject "count arity" 'fn main() { print(count("a")) }'
check_diff $TMPD/ache-reject.ache
reject "count int arg" 'fn main() { print(count("a", 1)) }'
check_diff $TMPD/ache-reject.ache
reject "count redefinition" 'fn count(a: string, b: string) -> int { return 0 } fn main() { }'
check_diff $TMPD/ache-reject.ache
# is_digit/is_alpha/is_space: ASCII byte predicates over int byte
# values; is_alpha is letters only (underscore is not alpha), and
# is_space is exactly the trim/fields set (space, tab, LF, CR) --
# vertical tab and form feed are not space here. Out-of-byte-range
# values are simply false, never a trap.
printf 'fn main() { print(is_digit(48)) print(is_digit(57)) print(is_digit(47)) print(is_digit(58)) print(is_alpha(65)) print(is_alpha(90)) print(is_alpha(97)) print(is_alpha(122)) print(is_alpha(95)) print(is_alpha(91)) print(is_space(32)) print(is_space(9)) print(is_space(10)) print(is_space(13)) print(is_space(11)) print(is_space(12)) print(is_digit(-1)) print(is_alpha(200)) print(is_space(0)) }\n' > $TMPD/ache-pred.ache
./seed/ache emit-c $TMPD/ache-pred.ache > $TMPD/ache-pred.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-pred $TMPD/ache-pred.c
out=$($TMPD/ache-pred) || { echo "FAIL byte predicates (rc=$?)"; exit 1; }
[ "$out" = "1
1
0
0
1
1
1
1
0
0
1
1
1
1
0
0
0
0
0" ] || { echo "FAIL byte predicates"; exit 1; }
check_diff $TMPD/ache-pred.ache
emit_diff $TMPD/ache-pred.ache
reject "is_digit string arg" 'fn main() { print(is_digit("a")) }'
check_diff $TMPD/ache-reject.ache
reject "is_alpha arity" 'fn main() { print(is_alpha(65, 66)) }'
check_diff $TMPD/ache-reject.ache
reject "is_space redefinition" 'fn is_space(c: int) -> bool { return true } fn main() { }'
check_diff $TMPD/ache-reject.ache
# is_nan/is_inf/is_finite classify floats without libm: exactly one
# of is_nan, is_inf, is_finite holds for any value, including the
# largest finite literal and both zeros
printf 'fn main() { let nan = 0.0 / 0.0 let inf = parse_float("inf") print(is_nan(nan)) print(is_nan(1.5)) print(is_nan(inf)) print(is_inf(inf)) print(is_inf(-inf)) print(is_inf(parse_float("1.7976931348623157e308"))) print(is_inf(0.0)) print(is_finite(1.5)) print(is_finite(-0.0)) print(is_finite(inf)) print(is_finite(nan)) print(is_finite(parse_float("5e-324"))) }\n' > $TMPD/ache-floatclass.ache
./seed/ache emit-c $TMPD/ache-floatclass.ache > $TMPD/ache-floatclass.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-floatclass $TMPD/ache-floatclass.c
out=$($TMPD/ache-floatclass) || { echo "FAIL float classification (rc=$?)"; exit 1; }
[ "$out" = "1
0
0
1
1
0
0
1
1
0
0
1" ] || { echo "FAIL float classification"; $TMPD/ache-floatclass; exit 1; }
check_diff $TMPD/ache-floatclass.ache
emit_diff $TMPD/ache-floatclass.ache
reject "is_nan int arg" 'fn main() { print(is_nan(1)) }'
check_diff $TMPD/ache-reject.ache
reject "is_inf arity" 'fn main() { print(is_inf(1.0, 2.0)) }'
check_diff $TMPD/ache-reject.ache
reject "is_finite redefinition" 'fn is_finite(x: float) -> bool { return true } fn main() { }'
check_diff $TMPD/ache-reject.ache
# floor/ceil round without libm: signed zero survives (ceil of a
# negative fraction is -0), values at and past 2^52 are already
# integral and pass through, nan/inf pass through, subnormals round
# to the nearest integer on their side of zero
printf 'fn main() { print(floor(1.5)) print(floor(-1.5)) print(ceil(1.5)) print(ceil(-1.5)) print(floor(-0.5)) print(ceil(-0.5)) print(floor(0.5)) print(ceil(0.5)) print(floor(-0.0)) print(ceil(-0.0)) print(floor(2.0)) print(ceil(-2.0)) print(floor(4503599627370495.5)) print(ceil(-4503599627370495.5)) print(floor(parse_float("1e308"))) print(is_nan(floor(0.0 / 0.0))) print(is_inf(ceil(parse_float("inf")))) print(floor(parse_float("5e-324"))) print(ceil(parse_float("-5e-324"))) }\n' > $TMPD/ache-floorceil.ache
./seed/ache emit-c $TMPD/ache-floorceil.ache > $TMPD/ache-floorceil.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-floorceil $TMPD/ache-floorceil.c
out=$($TMPD/ache-floorceil) || { echo "FAIL floor/ceil (rc=$?)"; exit 1; }
[ "$out" = "1
-2
2
-1
-1
-0
0
1
-0
-0
2
-2
4.5036e+15
-4.5036e+15
1e+308
1
1
0
-0" ] || { echo "FAIL floor/ceil"; $TMPD/ache-floorceil; exit 1; }
check_diff $TMPD/ache-floorceil.ache
emit_diff $TMPD/ache-floorceil.ache
reject "floor int arg" 'fn main() { print(floor(1)) }'
check_diff $TMPD/ache-reject.ache
reject "ceil arity" 'fn main() { print(ceil(1.0, 2.0)) }'
check_diff $TMPD/ache-reject.ache
reject "floor redefinition" 'fn floor(x: float) -> float { return x } fn main() { }'
check_diff $TMPD/ache-reject.ache
# sqrt is correctly rounded without libm (integer root of the
# scaled mantissa): exact on perfect squares, -0 stays -0, a
# negative input is nan, inf and subnormal inputs round right
printf 'fn main() { print(sqrt(2.0)) print(sqrt(4.0)) print(sqrt(0.25)) print(sqrt(0.0)) print(sqrt(-0.0)) print(is_nan(sqrt(-1.0))) print(sqrt(parse_float("inf"))) print(sqrt(1e308)) print(sqrt(parse_float("5e-324"))) print(sqrt(152399025.0)) }\n' > $TMPD/ache-sqrt.ache
./seed/ache emit-c $TMPD/ache-sqrt.ache > $TMPD/ache-sqrt.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-sqrt $TMPD/ache-sqrt.c
out=$($TMPD/ache-sqrt) || { echo "FAIL sqrt (rc=$?)"; exit 1; }
[ "$out" = "1.41421
2
0.5
0
-0
1
inf
1e+154
2.22276e-162
12345" ] || { echo "FAIL sqrt"; $TMPD/ache-sqrt; exit 1; }
check_diff $TMPD/ache-sqrt.ache
emit_diff $TMPD/ache-sqrt.ache
reject "sqrt int arg" 'fn main() { print(sqrt(4)) }'
check_diff $TMPD/ache-reject.ache
reject "sqrt redefinition" 'fn sqrt(x: float) -> float { return x } fn main() { }'
check_diff $TMPD/ache-reject.ache
# len/byte_at/slice share a one-entry string-length cache:
# alternating strings must never see each other's length, and
# bounds traps stay exact
printf 'fn main() { let a = "hello" let b = "hi" let mut i = 0 let mut sum = 0 while i < 1000 { sum += len(a) + len(b) + byte_at(a, 4) + byte_at(b, 1) i += 1 } print(sum) print(slice(a, 1, 3)) print(slice(b, 0, 2)) print(len("")) print(len(a + b)) }\n' > $TMPD/ache-strlencache.ache
./seed/ache emit-c $TMPD/ache-strlencache.ache > $TMPD/ache-strlencache.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-strlencache $TMPD/ache-strlencache.c
out=$($TMPD/ache-strlencache) || { echo "FAIL string length cache (rc=$?)"; exit 1; }
[ "$out" = "223000
el
hi
0
7" ] || { echo "FAIL string length cache"; $TMPD/ache-strlencache; exit 1; }
check_diff $TMPD/ache-strlencache.ache
emit_diff $TMPD/ache-strlencache.ache
printf 'fn main() { let a = "hello" print(len(a)) print(byte_at(a, 5)) }\n' > $TMPD/ache-byteoob.ache
./seed/ache emit-c $TMPD/ache-byteoob.ache > $TMPD/ache-byteoob.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-byteoob $TMPD/ache-byteoob.c
rc=0; $TMPD/ache-byteoob > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL byte_at bounds after cache rc=$rc"; exit 1; }
# upper/lower fold ASCII only; digits, punctuation and non-ASCII
# bytes pass through, the input string is not mutated
printf 'fn main() { let s = "Hello, World! 123" print(upper(s)) print(lower(s)) print(s) print(upper("")) print(lower("ABC xyz")) print(upper("a-z A-Z")) }\n' > $TMPD/ache-case.ache
./seed/ache emit-c $TMPD/ache-case.ache > $TMPD/ache-case.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-case $TMPD/ache-case.c
out=$($TMPD/ache-case) || { echo "FAIL upper/lower (rc=$?)"; exit 1; }
[ "$out" = "HELLO, WORLD! 123
hello, world! 123
Hello, World! 123

abc xyz
A-Z A-Z" ] || { echo "FAIL upper/lower"; exit 1; }
check_diff $TMPD/ache-case.ache
emit_diff $TMPD/ache-case.ache
reject "upper arity" 'fn main() { print(upper()) }'
check_diff $TMPD/ache-reject.ache
reject "lower int arg" 'fn main() { print(lower(1)) }'
check_diff $TMPD/ache-reject.ache
reject "upper redefinition" 'fn upper(s: string) -> string { return s } fn main() { }'
check_diff $TMPD/ache-reject.ache
reject "lower redefinition" 'fn lower(s: string) -> string { return s } fn main() { }'
check_diff $TMPD/ache-reject.ache
# repeat: zero or negative count and an empty string give "",
# an unallocatable result traps instead of wrapping the size
printf 'fn main() { print(repeat("ab", 3)) print(repeat("x", 1)) print(len(repeat("ab", 0))) print(len(repeat("ab", -2))) print(len(repeat("", 5))) print(repeat("-", 5)) }\n' > $TMPD/ache-repeat.ache
./seed/ache emit-c $TMPD/ache-repeat.ache > $TMPD/ache-repeat.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-repeat $TMPD/ache-repeat.c
out=$($TMPD/ache-repeat) || { echo "FAIL repeat (rc=$?)"; exit 1; }
[ "$out" = "ababab
x
0
0
0
-----" ] || { echo "FAIL repeat"; exit 1; }
check_diff $TMPD/ache-repeat.ache
emit_diff $TMPD/ache-repeat.ache
printf 'fn main() { print(repeat("ab", 9223372036854775807)) }\n' > $TMPD/ache-repeat-big.ache
./seed/ache emit-c $TMPD/ache-repeat-big.ache > $TMPD/ache-repeat-big.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-repeat-big $TMPD/ache-repeat-big.c
rc=0; $TMPD/ache-repeat-big > /dev/null 2> $TMPD/ache-repeat-big.err || rc=$?
[ $rc -eq 1 ] && grep -q "repeat: result too large" $TMPD/ache-repeat-big.err || { echo "FAIL repeat overflow rc=$rc"; exit 1; }
# a count under the size cap but far beyond allocatable memory
# must trap as out of memory (the checked allocator), not write
# through a null malloc result; "result too large" is only the
# size-cap trap above, matching the native backend's two traps
printf 'fn main() { print(repeat("a", 4000000000000000000)) }\n' > $TMPD/ache-repeat-oom.ache
./seed/ache emit-c $TMPD/ache-repeat-oom.ache > $TMPD/ache-repeat-oom.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-repeat-oom $TMPD/ache-repeat-oom.c
rc=0; $TMPD/ache-repeat-oom > /dev/null 2> $TMPD/ache-repeat-oom.err || rc=$?
[ $rc -eq 1 ] && grep -qx "out of memory" $TMPD/ache-repeat-oom.err || { echo "FAIL repeat oom rc=$rc"; exit 1; }
reject "repeat arity" 'fn main() { print(repeat("a")) }'
check_diff $TMPD/ache-reject.ache
reject "repeat string count" 'fn main() { print(repeat("a", "b")) }'
check_diff $TMPD/ache-reject.ache
reject "repeat redefinition" 'fn repeat(s: string, n: int) -> string { return s } fn main() { }'
check_diff $TMPD/ache-reject.ache
# trim_chars: byte cutset from both ends; empty cutset is the
# identity, an all-cutset string trims to ""
printf 'fn main() { print(trim_chars("xxhelloxy", "xy")) print(trim_chars("  hi  ", "")) print(len(trim_chars("aaa", "a"))) print(trim_chars("abca", "ac")) print(trim_chars("", "x")) }\n' > $TMPD/ache-trimchars.ache
./seed/ache emit-c $TMPD/ache-trimchars.ache > $TMPD/ache-trimchars.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-trimchars $TMPD/ache-trimchars.c
out=$($TMPD/ache-trimchars) || { echo "FAIL trim_chars (rc=$?)"; exit 1; }
[ "$out" = "hello
  hi  
0
b" ] || { echo "FAIL trim_chars"; exit 1; }
check_diff $TMPD/ache-trimchars.ache
emit_diff $TMPD/ache-trimchars.ache
reject "trim_chars arity" 'fn main() { print(trim_chars("a")) }'
check_diff $TMPD/ache-reject.ache
reject "trim_chars int cutset" 'fn main() { print(trim_chars("a", 1)) }'
check_diff $TMPD/ache-reject.ache
reject "trim_chars redefinition" 'fn trim_chars(s: string, c: string) -> string { return s } fn main() { }'
check_diff $TMPD/ache-reject.ache
# a long cutset must not make trim_chars quadratic: the cutset is
# tabled once, so 100k of string against 100k of cutset is instant
printf 'fn main() { print(len(trim_chars(repeat("a", 100000), repeat("b", 100000) + "a"))) print(len(trim_chars(repeat("ab", 50000), repeat("c", 100000)))) }\n' > $TMPD/ache-trimchars-big.ache
./seed/ache emit-c $TMPD/ache-trimchars-big.ache > $TMPD/ache-trimchars-big.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-trimchars-big $TMPD/ache-trimchars-big.c
out=$($TO $TMPD/ache-trimchars-big) || { echo "FAIL trim_chars long cutset (rc=$?)"; exit 1; }
[ "$out" = "0
100000" ] || { echo "FAIL trim_chars long cutset"; exit 1; }
emit_diff $TMPD/ache-trimchars-big.ache
# alternating len/byte_at/ends_with over two long strings must
# stay linear: the length cache has 64 slots, so neither string
# evicts the other (one entry made this quadratic)
printf 'fn main() { let a = repeat("a", 200000) let b = repeat("b", 200000) let mut sum = 0 let mut i = 0 while i < 200000 { sum += byte_at(a, i) + byte_at(b, i) + len(a) + len(b) if ends_with(a, "a") { sum += 1 } i += 1 } print(sum) }\n' > $TMPD/ache-lencache.ache
./seed/ache emit-c $TMPD/ache-lencache.ache > $TMPD/ache-lencache.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-lencache $TMPD/ache-lencache.c
out=$($TO $TMPD/ache-lencache) || { echo "FAIL length cache alternation (rc=$?)"; exit 1; }
[ "$out" = "80039200000" ] || { echo "FAIL length cache alternation"; exit 1; }
emit_diff $TMPD/ache-lencache.ache
# pad_left/pad_right: byte width, pad string cycles and truncates;
# already-wide and negative widths pass through, an empty pad traps
# only when padding is needed, huge widths trap instead of wrapping
printf 'fn main() { print(pad_left("42", 5, "0")) print(pad_right("ab", 5, "xy")) print(pad_left("hello", 3, "0")) print(pad_right("hi", -1, "x")) print(pad_left("hi", 2, "")) print(pad_left("", 3, "ab")) }\n' > $TMPD/ache-pad.ache
./seed/ache emit-c $TMPD/ache-pad.ache > $TMPD/ache-pad.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-pad $TMPD/ache-pad.c
out=$($TMPD/ache-pad) || { echo "FAIL pad (rc=$?)"; exit 1; }
[ "$out" = "00042
abxyx
hello
hi
hi
aba" ] || { echo "FAIL pad"; exit 1; }
check_diff $TMPD/ache-pad.ache
emit_diff $TMPD/ache-pad.ache
printf 'fn main() { print(pad_left("a", 5, "")) }\n' > $TMPD/ache-pad-empty.ache
./seed/ache emit-c $TMPD/ache-pad-empty.ache > $TMPD/ache-pad-empty.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-pad-empty $TMPD/ache-pad-empty.c
rc=0; $TMPD/ache-pad-empty > /dev/null 2> $TMPD/ache-pad-empty.err || rc=$?
[ $rc -eq 1 ] && grep -q "pad_left: empty pad" $TMPD/ache-pad-empty.err || { echo "FAIL pad empty rc=$rc"; exit 1; }
printf 'fn main() { print(pad_right("a", 9223372036854775807, "x")) }\n' > $TMPD/ache-pad-big.ache
./seed/ache emit-c $TMPD/ache-pad-big.ache > $TMPD/ache-pad-big.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-pad-big $TMPD/ache-pad-big.c
rc=0; $TMPD/ache-pad-big > /dev/null 2> $TMPD/ache-pad-big.err || rc=$?
[ $rc -eq 1 ] && grep -q "pad_right: result too large" $TMPD/ache-pad-big.err || { echo "FAIL pad big rc=$rc"; exit 1; }
reject "pad_left arity" 'fn main() { print(pad_left("a", 5)) }'
check_diff $TMPD/ache-reject.ache
reject "pad_right string width" 'fn main() { print(pad_right("a", "5", "x")) }'
check_diff $TMPD/ache-reject.ache
reject "pad_left redefinition" 'fn pad_left(s: string, w: int, p: string) -> string { return s } fn main() { }'
check_diff $TMPD/ache-reject.ache
# hex integer literals: 0x/0X, underscores between digits, value
# capped at int64 max like decimal; match patterns key by value,
# so 0x10 duplicates 16 and -0x0 duplicates 0
printf 'fn main() { print(0xFF) print(0X10) print(0xdead_beef) print(0x0) print(-0xA) print(0x7FFFFFFFFFFFFFFF) print(0xCC & 0x0F) let x = 0x2A print(match x { 0x2a => 1, _ => 0 }) }\n' > $TMPD/ache-hex.ache
./seed/ache emit-c $TMPD/ache-hex.ache > $TMPD/ache-hex.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-hex $TMPD/ache-hex.c
out=$($TMPD/ache-hex) || { echo "FAIL hex literals (rc=$?)"; exit 1; }
[ "$out" = "255
16
3735928559
0
-10
9223372036854775807
12
1" ] || { echo "FAIL hex literals"; exit 1; }
./seed/ache lex $TMPD/ache-hex.ache > $TMPD/ache-seed.tokens
$TMPD/ache-lex $TMPD/ache-hex.ache > $TMPD/ache-self.tokens
diff $TMPD/ache-seed.tokens $TMPD/ache-self.tokens
./seed/ache parse $TMPD/ache-hex.ache > $TMPD/ache-seed.ast
$TMPD/ache-parse $TMPD/ache-hex.ache > $TMPD/ache-self.ast
diff $TMPD/ache-seed.ast $TMPD/ache-self.ast
check_diff $TMPD/ache-hex.ache
emit_diff $TMPD/ache-hex.ache
printf 'fn main() { print(0x) }\n' > $TMPD/ache-badhex.ache
se=0; ./seed/ache lex $TMPD/ache-badhex.ache > $TMPD/ache-seed.out 2> $TMPD/ache-seed.err || se=$?
ee=0; $TMPD/ache-lex $TMPD/ache-badhex.ache > $TMPD/ache-self.out 2> $TMPD/ache-self.err || ee=$?
[ $se -eq 1 ] && [ $ee -eq 1 ] || { echo "FAIL bad hex exit ($se/$ee)"; exit 1; }
[ ! -s $TMPD/ache-seed.out ] && [ ! -s $TMPD/ache-self.out ] || { echo "FAIL bad hex stdout not empty"; exit 1; }
diff $TMPD/ache-seed.err $TMPD/ache-self.err
check_diff $TMPD/ache-badhex.ache
emit_diff $TMPD/ache-badhex.ache
reject "hex underscore only" 'fn main() { print(0x_) }'
check_diff $TMPD/ache-reject.ache
reject "hex out of range" 'fn main() { print(0x8000000000000000) }'
# float literals out of double range are rejected like oversized
# ints: overflow to inf and underflow of a nonzero literal to zero
# would otherwise trip gcc -Woverflow under -Werror or silently
# change the value; rounding to the largest finite double or to a
# subnormal stays legal
{ printf 'fn main() { print('; head -c 400 /dev/zero | tr '\0' 9; printf '.0) }\n'; } > $TMPD/ache-floatbig.ache
expect_fail 1 "float overflow accepted" ./seed/ache check $TMPD/ache-floatbig.ache 2>/dev/null
check_diff $TMPD/ache-floatbig.ache
emit_diff $TMPD/ache-floatbig.ache
{ printf 'fn main() { print(0.'; head -c 400 /dev/zero | tr '\0' 0; printf '1) }\n'; } > $TMPD/ache-floattiny.ache
expect_fail 1 "float underflow accepted" ./seed/ache check $TMPD/ache-floattiny.ache 2>/dev/null
check_diff $TMPD/ache-floattiny.ache
emit_diff $TMPD/ache-floattiny.ache
{ printf 'fn main() { print(17976931348623157'; head -c 292 /dev/zero | tr '\0' 0; printf '.0) print(0.'; head -c 323 /dev/zero | tr '\0' 0; printf '5) }\n'; } > $TMPD/ache-floatbound.ache
./seed/ache emit-c $TMPD/ache-floatbound.ache > $TMPD/ache-floatbound.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-floatbound $TMPD/ache-floatbound.c
out=$($TMPD/ache-floatbound) || { echo "FAIL float boundary literals (rc=$?)"; exit 1; }
[ "$out" = "1.79769e+308
4.94066e-324" ] || { echo "FAIL float boundary literals"; exit 1; }
check_diff $TMPD/ache-floatbound.ache
emit_diff $TMPD/ache-floatbound.ache
# exponent float literals: 1e3, 1.5e-3, 2E+2; a zero mantissa
# stays zero however large the exponent digits, and range checks
# apply to exponent form exactly as to plain form
printf 'fn main() { print(1e3) print(1.5e-3) print(2E+2) print(0e-999) print(0.0e999) print(str_float(1.7976931348623157e308)) print(str_float(5e-324)) print(1_0e1_0) }\n' > $TMPD/ache-floatexp.ache
./seed/ache emit-c $TMPD/ache-floatexp.ache > $TMPD/ache-floatexp.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-floatexp $TMPD/ache-floatexp.c
out=$($TMPD/ache-floatexp) || { echo "FAIL exponent float literals (rc=$?)"; exit 1; }
[ "$out" = "1000
0.0015
200
0
0
1.7976931348623157e+308
5e-324
1e+11" ] || { echo "FAIL exponent float literals"; $TMPD/ache-floatexp; exit 1; }
check_diff $TMPD/ache-floatexp.ache
emit_diff $TMPD/ache-floatexp.ache
reject "float bare exponent" 'fn main() { print(1e) }'
check_diff $TMPD/ache-reject.ache
reject "float exponent sign only" 'fn main() { print(1.5e+) }'
check_diff $TMPD/ache-reject.ache
reject "float exponent overflow" 'fn main() { print(1e999) }'
check_diff $TMPD/ache-reject.ache
reject "float exponent underflow" 'fn main() { print(1e-999) }'
check_diff $TMPD/ache-reject.ache
# float match arms key by value: exponent and plain spellings of
# one value duplicate, and -0e5 duplicates 0.0
reject "exponent duplicate arm" 'fn main() { print(match 1000.0 { 1e3 => 1, 1000.0 => 2, _ => 3 }) }'
check_diff $TMPD/ache-reject.ache
reject "exponent case duplicate arm" 'fn main() { print(match 1000.0 { 1E3 => 1, 1e3 => 2, _ => 3 }) }'
check_diff $TMPD/ache-reject.ache
reject "negative zero exponent arm" 'fn main() { print(match 0.0 { -0e5 => 1, 0.0 => 2, _ => 3 }) }'
check_diff $TMPD/ache-reject.ache
printf 'fn main() { print(match 1.5e3 { 1e3 => 1, 1.5e3 => 2, _ => 3 }) }\n' > $TMPD/ache-exparm.ache
./seed/ache emit-c $TMPD/ache-exparm.ache > $TMPD/ache-exparm.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-exparm $TMPD/ache-exparm.c
out=$($TMPD/ache-exparm) || { echo "FAIL exponent match arm (rc=$?)"; exit 1; }
[ "$out" = "2" ] || { echo "FAIL exponent match arm"; exit 1; }
check_diff $TMPD/ache-exparm.ache
emit_diff $TMPD/ache-exparm.ache
check_diff $TMPD/ache-reject.ache
reject "hex duplicate arm" 'fn main() { let x = 16 print(match x { 0x10 => 1, 16 => 2, _ => 3 }) }'
check_diff $TMPD/ache-reject.ache
reject "hex negative zero arm" 'fn main() { let x = 0 print(match x { -0x0 => 1, 0 => 2, _ => 3 }) }'
check_diff $TMPD/ache-reject.ache
reject "hex trailing ident" 'fn main() { print(0x1g) }'
check_diff $TMPD/ache-reject.ache
# stdout write failure must not exit 0 with the output silently
# lost: every command reports it as an IO error (exit 2) with a
# stderr diagnostic. /dev/full is Linux/BSD; skip where absent.
if [ -w /dev/full ]; then
    for args in "emit-c examples/fib.ache" "--help" "lex examples/fib.ache" \
            "parse examples/fib.ache" "check examples/fib.ache" \
            "info $TMPD/ache-fib.acheb" "dump $TMPD/ache-fib.acheb"; do
        rc=0; ./seed/ache $args > /dev/full 2> $TMPD/ache-full.err || rc=$?
        [ $rc -eq 2 ] && grep -q "stdout: write failed" $TMPD/ache-full.err || { echo "FAIL stdout /dev/full: $args rc=$rc"; exit 1; }
    done
fi
# generated programs follow the same rule on every exit path:
# fallthrough, return print(...), and exit(0) report a stdout or
# stderr write failure as exit 2; an explicit nonzero exit code
# is kept as-is
printf 'fn main() { print("hello") eprint("oops") }\n' > $TMPD/ache-wfull.ache
./seed/ache emit-c $TMPD/ache-wfull.ache > $TMPD/ache-wfull.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-wfull $TMPD/ache-wfull.c
emit_diff $TMPD/ache-wfull.ache
printf 'fn main() { print("x") return print("y") }\n' > $TMPD/ache-wfull2.ache
./seed/ache emit-c $TMPD/ache-wfull2.ache > $TMPD/ache-wfull2.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-wfull2 $TMPD/ache-wfull2.c
printf 'fn main() { print("x") exit(0) }\n' > $TMPD/ache-wfull3.ache
./seed/ache emit-c $TMPD/ache-wfull3.ache > $TMPD/ache-wfull3.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-wfull3 $TMPD/ache-wfull3.c
printf 'fn main() { print("x") exit(3) }\n' > $TMPD/ache-wfull4.ache
./seed/ache emit-c $TMPD/ache-wfull4.ache > $TMPD/ache-wfull4.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-wfull4 $TMPD/ache-wfull4.c
# a valued return from main, and any exit code the OS reports
# as 0 (256), take the same delivery check as exit(0)
printf 'fn main() -> int { print("x") return 0 }\n' > $TMPD/ache-wfull5.ache
./seed/ache emit-c $TMPD/ache-wfull5.ache > $TMPD/ache-wfull5.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-wfull5 $TMPD/ache-wfull5.c
emit_diff $TMPD/ache-wfull5.ache
printf 'fn main() { print("x") exit(256) }\n' > $TMPD/ache-wfull6.ache
./seed/ache emit-c $TMPD/ache-wfull6.ache > $TMPD/ache-wfull6.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-wfull6 $TMPD/ache-wfull6.c
emit_diff $TMPD/ache-wfull6.ache
printf 'fn main() -> int { print("x") return 256 }\n' > $TMPD/ache-wfull7.ache
./seed/ache emit-c $TMPD/ache-wfull7.ache > $TMPD/ache-wfull7.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-wfull7 $TMPD/ache-wfull7.c
emit_diff $TMPD/ache-wfull7.ache
if [ -w /dev/full ]; then
    rc=0; $TMPD/ache-wfull > /dev/full 2> $TMPD/ache-full.err || rc=$?
    [ $rc -eq 2 ] && grep -q "stdout: write failed" $TMPD/ache-full.err || { echo "FAIL generated stdout /dev/full rc=$rc"; exit 1; }
    rc=0; $TMPD/ache-wfull 2> /dev/full > /dev/null || rc=$?
    [ $rc -eq 2 ] || { echo "FAIL generated stderr /dev/full rc=$rc"; exit 1; }
    for prog in $TMPD/ache-wfull2 $TMPD/ache-wfull3 $TMPD/ache-wfull5 $TMPD/ache-wfull6 $TMPD/ache-wfull7; do
        rc=0; $prog > /dev/full 2>/dev/null || rc=$?
        [ $rc -eq 2 ] || { echo "FAIL $prog /dev/full rc=$rc"; exit 1; }
    done
    rc=0; $TMPD/ache-wfull4 > /dev/full 2>/dev/null || rc=$?
    [ $rc -eq 3 ] || { echo "FAIL exit(3) not kept rc=$rc"; exit 1; }
fi
for prog in $TMPD/ache-wfull $TMPD/ache-wfull5 $TMPD/ache-wfull6 $TMPD/ache-wfull7; do
    $prog > /dev/null 2>/dev/null || { echo "FAIL $prog normal exit"; exit 1; }
done
# a closed pipe is the same IO error, not a SIGPIPE death (141)
# with no diagnostic: seed CLI (emit-c and lex alike) and the
# generated program all ignore SIGPIPE and report exit 2.
# pipefail (set at the top) makes rc the failing side's status.
rc=0; ./seed/ache emit-c compiler/emit.ache 2> $TMPD/ache-pipe.err | head -c 10 > /dev/null || rc=$?
[ $rc -eq 2 ] && grep -q "stdout: write failed" $TMPD/ache-pipe.err || { echo "FAIL seed closed pipe rc=$rc"; exit 1; }
printf 'fn main() { for i in 0..20000 { print("0123456789") } }\n' > $TMPD/ache-spam.ache
./seed/ache emit-c $TMPD/ache-spam.ache > $TMPD/ache-spam.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-spam $TMPD/ache-spam.c
rc=0; $TMPD/ache-spam 2> $TMPD/ache-pipe.err | head -c 10 > /dev/null || rc=$?
[ $rc -eq 2 ] && grep -q "stdout: write failed" $TMPD/ache-pipe.err || { echo "FAIL generated closed pipe rc=$rc"; exit 1; }
{ i=0; while [ $i -lt 5000 ]; do printf 'fn f%d() { print(12345) }\n' $i; i=$((i+1)); done; } > $TMPD/ache-biglex.ache
rc=0; ./seed/ache lex $TMPD/ache-biglex.ache 2> $TMPD/ache-pipe.err | head -c 10 > /dev/null || rc=$?
[ $rc -eq 2 ] && grep -q "stdout: write failed" $TMPD/ache-pipe.err || { echo "FAIL ache lex closed pipe rc=$rc"; exit 1; }
if [ -w /dev/full ]; then
    rc=0; ./seed/ache lex examples/vision/hello.ache > /dev/full 2> $TMPD/ache-pipe.err || rc=$?
    [ $rc -eq 2 ] && grep -q "stdout: write failed" $TMPD/ache-pipe.err || { echo "FAIL ache lex /dev/full rc=$rc"; exit 1; }
fi
# a file-size limit is the same IO error, not a SIGXFSZ death
# (153) with no diagnostic: all of them ignore SIGXFSZ too.
# ulimit -f units vary (512 or 1024 bytes); either is far below
# the output these produce.
rc=0; ( ulimit -f 1; ./seed/ache emit-c compiler/emit.ache > $TMPD/ache-xfsz.out 2> $TMPD/ache-pipe.err ) || rc=$?
[ $rc -eq 2 ] && grep -q "stdout: write failed" $TMPD/ache-pipe.err || { echo "FAIL seed file-size limit rc=$rc"; exit 1; }
rc=0; ( ulimit -f 1; $TMPD/ache-spam > $TMPD/ache-xfsz.out 2> $TMPD/ache-pipe.err ) || rc=$?
[ $rc -eq 2 ] && grep -q "stdout: write failed" $TMPD/ache-pipe.err || { echo "FAIL generated file-size limit rc=$rc"; exit 1; }
rc=0; ( ulimit -f 1; ./seed/ache lex $TMPD/ache-biglex.ache > $TMPD/ache-xfsz.out 2> $TMPD/ache-pipe.err ) || rc=$?
[ $rc -eq 2 ] && grep -q "stdout: write failed" $TMPD/ache-pipe.err || { echo "FAIL ache lex file-size limit rc=$rc"; exit 1; }
# a raw CR byte inside a string is legal and keeps its value;
# codegen escapes it so the C literal stays valid under -Werror
printf 'fn main() { print(len("a\rb")) print("a\rb" == "a\\rb") print(match "x\ry" { "x\\ry" => 7, _ => 0 }) }\n' > $TMPD/ache-rawcr.ache
./seed/ache emit-c $TMPD/ache-rawcr.ache > $TMPD/ache-rawcr.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-rawcr $TMPD/ache-rawcr.c
out=$($TMPD/ache-rawcr) || { echo "FAIL raw CR string (rc=$?)"; exit 1; }
[ "$out" = "3
1
7" ] || { echo "FAIL raw CR string"; exit 1; }
check_diff $TMPD/ache-rawcr.ache
emit_diff $TMPD/ache-rawcr.ache
# a long literal containing one raw CR must not send the
# self-hosted emitter quadratic (chr-by-chr += retained every
# prefix); emit_diff runs it under the timeout and byte-compares
{ printf 'fn main() { print(len("'; head -c 100000 /dev/zero | tr '\0' 'a'; printf '\r")) }\n'; } > $TMPD/ache-longcr.ache
./seed/ache emit-c $TMPD/ache-longcr.ache > $TMPD/ache-longcr.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-longcr $TMPD/ache-longcr.c
out=$($TMPD/ache-longcr) || { echo "FAIL long raw CR literal (rc=$?)"; exit 1; }
[ "$out" = "100001" ] || { echo "FAIL long raw CR literal"; exit 1; }
emit_diff $TMPD/ache-longcr.ache
# string match arms duplicate by decoded value: a raw tab and
# the \t escape (likewise raw CR and \r) are the same arm
printf 'fn main() { print(match "a\tb" { "a\\tb" => 1, "a\tb" => 2, _ => 0 }) }\n' > $TMPD/ache-dupstr.ache
rc=0; ./seed/ache check $TMPD/ache-dupstr.ache 2>/dev/null || rc=$?
[ $rc -eq 1 ] || { echo "FAIL duplicate string arm tab rc=$rc"; exit 1; }
check_diff $TMPD/ache-dupstr.ache
printf 'fn main() { print(match "a\rb" { "a\\rb" => 1, "a\rb" => 2, _ => 0 }) }\n' > $TMPD/ache-dupstr2.ache
rc=0; ./seed/ache check $TMPD/ache-dupstr2.ache 2>/dev/null || rc=$?
[ $rc -eq 1 ] || { echo "FAIL duplicate string arm CR rc=$rc"; exit 1; }
check_diff $TMPD/ache-dupstr2.ache
printf 'fn main() { print(match "a\tb" { "a\\tb" => 1, "a\\rc" => 2, _ => 0 }) }\n' > $TMPD/ache-nodupstr.ache
./seed/ache emit-c $TMPD/ache-nodupstr.ache > $TMPD/ache-nodupstr.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-nodupstr $TMPD/ache-nodupstr.c
out=$($TMPD/ache-nodupstr) || { echo "FAIL distinct string arms (rc=$?)"; exit 1; }
[ "$out" = "1" ] || { echo "FAIL distinct string arms"; exit 1; }
check_diff $TMPD/ache-nodupstr.ache
emit_diff $TMPD/ache-nodupstr.ache
# a long string arm containing an escape must not send the
# self-hosted checker quadratic either, and its decoded key must
# still collide with the same arm spelled with a raw tab
{ printf 'fn main() { print(match "x" { "'; head -c 100000 /dev/zero | tr '\0' 'a'; printf '\\t" => 1, "'; head -c 100000 /dev/zero | tr '\0' 'a'; printf '\t" => 2, _ => 0 }) }\n'; } > $TMPD/ache-longarm.ache
rc=0; ./seed/ache check $TMPD/ache-longarm.ache 2>/dev/null || rc=$?
[ $rc -eq 1 ] || { echo "FAIL duplicate long string arm rc=$rc"; exit 1; }
check_diff $TMPD/ache-longarm.ache
# native backend: compiler/elf.ache encodes x86-64 itself (labels
# with rel32 fixups), lays out an ELF64 executable around the code
# (no cc/as/ld) and writes it with write_bytes. The demo program
# prints hello, fib(10) through a native print_int runtime
# (decimal conversion, sign slot, unsigned div loop), then an
# arithmetic row (imul, signed idiv quotient/remainder, shifts by
# cl, and/or/xor, INT64_MIN via mov imm64, cmp-imm8/setcc
# booleans, an imm32 add, movzx byte loads, generic
# [ptr + disp32] addressing incl. the rsp SIB form, indexed
# [base + index * scale + disp32] array load/store and byte load,
# not and inc, generic lea and byte stores with displacement,
# and a fixup addend into the message pool, and a rip-relative
# qword load of a rodata constant, constant shifts, and
# imul by immediate, and indirect call/jmp through a
# register, indexed lea, and a writable global slot in its
# own RW page, stored and loaded rip-relative, and byte
# stores through r12/r13/rsp pointers, and a seven-argument
# call through the frame/calling-convention layer: six register
# arguments spilled to slots, one stack argument past a pad
# slot, callee-saved rbx/r12 sentinels restored, and checked
# div/mod/shift through the trap runtime, a BSS slot
# that starts zero with no file bytes, and a mmap bump arena:
# a zero-size allocation still taking a writable 16-byte slot,
# 16-byte alignment, zero-filled fresh memory, an oversized
# request taking its own chunk, and write_all looping over
# short writes, returning -EBADF for a bad descriptor, and
# memcpy/memset/memcmp byte loops: destination returned
# unchanged, bytes read back across both halves of the buffer,
# memcmp equal/less/greater/prefix/empty, negative lengths as
# no-ops, and strlen/strcat/strcmp:
# arena-built "ache native" written at its strlen, empty left
# side, strcmp equal/less/greater/prefix/empty, print_str
# of a word and of the empty string, byte_at first/last,
# slice middle/empty-at-end/whole, chr letters and a
# high byte read back unsigned, str zero/negative/
# INT64_MIN and the exact strlen of str(-1), parse_int
# plain/whitespace-sign/plus/INT64_MIN and a str round
# trip, starts_with prefix/near-miss/empty/too-long,
# ends_with suffix/whole/prefix-not-suffix/empty/too-long,
# is_digit/is_alpha range ends and outsides, is_space exact
# set with vertical tab and form feed excluded, upper/lower
# mixed case with input unchanged and empty, trim keeping
# the inner space, not trimming vertical tab / form feed,
# and all-space trimming to empty, index_of plain and
# empty-needle hits, empty-string and too-long misses,
# KMP fallback hits and a partial-match miss,
# index_of_from hits at/after start, empty needle at
# start and at the end, and misses, contains
# hit-at-zero/miss/empty-needle, last_index_of plain/
# overlapping/last-of-several hits, empty needle at the
# end, and misses, count non-overlapping/empty-needle/
# miss/every-byte, repeat copies/identity/empty
# results, trim_chars both-ends/longer-cut/empty-cut/
# all-cut/empty, pad_left/pad_right cycling pad
# truncated mid-cycle, already-wide pass-through,
# empty pad tolerated unneeded, empty string, one-byte
# pad, replace non-overlapping/empty-from/miss/too-long
# from/growing/deleting/empty/whole-string/KMP-fallback/
# mid-string, path_join seam/absolute/empty-a/
# trailing-slashes/root/empty-b/both-empty, path_dir/
# path_base trailing-slash/bare/root/doubled/empty,
# path_ext/path_stem dot-kept/leading-dots/dir-dot/
# trailing-dot/root/empty, stat probes: root exists and
# is a dir with size -1, a regular file is no dir and has
# positive size, a device is neither dir nor file, a
# missing path and the empty string are false and -1,
# filesystem mutations: mkdir once then again, the
# directory refusing remove/rename but taking
# make_executable, missing parent/source false, and a
# created file renaming and removing once each, clocks:
# both readings positive and a short sleep moving the
# monotonic clock forward);
# output is deterministic once the demo directory the
# program leaves behind is removed before the run.
# Executing the result needs Linux x86_64; building it does not.
./seed/ache emit-c compiler/elf.ache > $TMPD/ache-elf.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-elf $TMPD/ache-elf.c
$TMPD/ache-elf $TMPD/ache-hello
$TMPD/ache-elf $TMPD/ache-hello2
cmp $TMPD/ache-hello $TMPD/ache-hello2
# elf rejects extra arguments like every other tool, instead
# of silently ignoring everything past the output path
rm -f $TMPD/ache-elf-extra-out
rc=0; $TMPD/ache-elf $TMPD/ache-elf-extra-out extra > /dev/null 2> $TMPD/ache-cli.err || rc=$?
[ $rc -eq 2 ] || { echo "FAIL elf extra argument rc=$rc"; exit 1; }
grep -q "^usage:" $TMPD/ache-cli.err || { echo "FAIL elf extra argument message"; exit 1; }
[ ! -e $TMPD/ache-elf-extra-out ] || { echo "FAIL elf extra argument wrote output"; exit 1; }
rc=0; $TMPD/ache-elf > /dev/null 2> $TMPD/ache-cli.err || rc=$?
[ $rc -eq 2 ] || { echo "FAIL elf no argument rc=$rc"; exit 1; }
grep -q "^usage:" $TMPD/ache-cli.err || { echo "FAIL elf no argument message"; exit 1; }
# elf --help prints usage instead of writing an executable
# literally named --help into the working directory
(cd "$TMPD" && $TMPD/ache-elf --help > $TMPD/ache-cli.out 2> $TMPD/ache-cli.err) || { echo "FAIL elf --help rc"; exit 1; }
grep -q "^usage:" $TMPD/ache-cli.out || { echo "FAIL elf --help output"; exit 1; }
[ ! -e "$TMPD/--help" ] || { echo "FAIL elf --help wrote a file"; exit 1; }
# same trap for --version/-V, and the version it prints must match
# the seed CLI's so the two cannot drift apart
for flag in --version -V; do
    (cd "$TMPD" && $TMPD/ache-elf $flag > $TMPD/ache-cli.out 2> $TMPD/ache-cli.err) || { echo "FAIL elf $flag rc"; exit 1; }
    out=$(cat $TMPD/ache-cli.out) || { echo "FAIL elf $flag output (rc=$?)"; exit 1; }
    want=$(./seed/ache --version) || { echo "FAIL elf $flag output (rc=$?)"; exit 1; }
    [ "$out" = "$want" ] || { echo "FAIL elf $flag output"; cat $TMPD/ache-cli.out; exit 1; }
    [ ! -e "$TMPD/$flag" ] || { echo "FAIL elf $flag wrote a file"; exit 1; }
done
# defining a label twice is a code-generator bug: the build must
# fail and produce no output file, not silently retarget fixups
sed 's/label_define(msg)/label_define(msg)\n    label_define(msg)/' compiler/elf.ache > $TMPD/ache-elf-dup.ache
./seed/ache emit-c $TMPD/ache-elf-dup.ache > $TMPD/ache-elf-dup.c
cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-elf-dup $TMPD/ache-elf-dup.c
rm -f $TMPD/ache-dup-out
expect_fail 1 "duplicate label accepted" $TMPD/ache-elf-dup $TMPD/ache-dup-out 2>/dev/null
[ ! -e $TMPD/ache-dup-out ] || { echo "FAIL duplicate label wrote output"; exit 1; }
out=$(wc -c < $TMPD/ache-hello) || { echo "FAIL elf size (rc=$?)"; exit 1; }
[ "$out" -eq 20488 ] || { echo "FAIL elf size"; exit 1; }
if [ "$OS" = "Linux" ] && [ "$ARCH" = "x86_64" ]; then
    rmdir $TMPD/ache-native-demo-dir 2>/dev/null || true
    rm -f $TMPD/ache-native-demo-file $TMPD/ache-native-demo-moved
    rc=0; out=$($TMPD/ache-hello) || rc=$?
    [ "$out" = "hello
55
42
-3
-2
1024
256
16
195
-9223372036854775808
1
1
0
1
1234
104
111
222
65
20
101
-6
42
66
67
108
987654321
96
-32
125
-39
700000
21
77
30
1111
4242
0
777
68
69
70
280
1000
2000
-123456789
5000000000
-5000000000
14
2
0
-9223372036854775808
-16
77
16
32
1110
0
65
write_all ok
-9
0
0
65
104
111
0
-1
1
0
0
65
65
0
4
0
ache native
11
4
97
0
-1
1
-101
101
-97
ache

7
97
101
ch

ache
A
z
200
0
-42
-9223372036854775808
2
123456
-7
8
-9223372036854775808
-99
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
1
0
0
0
0
1
1
0
0
1
1
0
1
1
1
1
0
0
0
ABC9ZZ
abc9zz
aBc9zZ

ache native
6
0
1
0
0
-1
-1
1
2
-1
0
0
1
-1
1
2
4
-1
0
1
0
1
1
0
1
1
2
4
0
-1
-1
-1
0
1
2
1
5
1
1
0
3
achachach
9
ache
aaaaa
0
0
0
ache
b
a
ache
0
0
xyxache
achexyx
ache
ache
aaa
acheaa
aaaaache
aa
ache
ache
ache
xyxyxy
acheyx
0
xy
axy
axye
a/b/xy
/c
xy
a/xy
/xy
/xy
a/b
a
0
a
0
/
a
a
/
/
0
0
b
b
0
0
ache
a
.gz
b.tar
0
.gitignore
.txt
.hidden
.
b
0
c
0
..
0
b
0
0
1
0
0
1
0
0
1
0
0
-1
-1
-1
1
1
0
1
0
0
1
0
0
1
0
1
1
0
0
1
1
1" ] && [ $rc -eq 0 ] || { echo "FAIL elf hello rc=$rc out=$out"; exit 1; }
    # trap runtime: sed variants that divide by zero, overflow
    # INT64_MIN / -1, shift by 64, allocate a negative size and
    # read one byte past a string, slice past its end,
    # chr the terminator, parse a spoiled number, parse
    # one past INT64_MIN, repeat past a shrunk size
    # limit, pad with an empty pad, pad past the width
    # limit, replace past a shrunk size limit, sleep
    # for a negative duration and search from past the
    # end of a string must print the seed
    # runtime's message to stderr and exit 1, not fault
    sed 's/emit_mov_imm32(rsi, 7) \/\/ checked divisor/emit_mov_imm32(rsi, 0) \/\/ checked divisor/' compiler/elf.ache > $TMPD/ache-elf-trap0.ache
    sed 's/emit_call(mod_fn) \/\/ checked mod edge/emit_call(div_fn) \/\/ checked mod edge/' compiler/elf.ache > $TMPD/ache-elf-trap1.ache
    sed 's/emit_mov_imm32(rsi, 63) \/\/ checked shift count/emit_mov_imm32(rsi, 64) \/\/ checked shift count/' compiler/elf.ache > $TMPD/ache-elf-trap2.ache
    sed 's/emit_mov_imm32(rdi, 24) \/\/ arena alloc/emit_mov_imm(rdi, -1) \/\/ arena alloc/' compiler/elf.ache > $TMPD/ache-elf-trap3.ache
    sed 's/emit_mov_imm32(rsi, 3) \/\/ byte_at last/emit_mov_imm32(rsi, 4) \/\/ byte_at last/' compiler/elf.ache > $TMPD/ache-elf-trap4.ache
    sed 's/emit_mov_imm32(rdx, 3) \/\/ slice end/emit_mov_imm32(rdx, 5) \/\/ slice end/' compiler/elf.ache > $TMPD/ache-elf-trap5.ache
    sed 's/emit_mov_imm32(rdi, 65) \/\/ chr demo/emit_mov_imm32(rdi, 0) \/\/ chr demo/' compiler/elf.ache > $TMPD/ache-elf-trap6.ache
    sed 's/emit_bytes("123456")/emit_bytes("12x456")/' compiler/elf.ache > $TMPD/ache-elf-trap7.ache
    sed 's/emit_bytes("-9223372036854775808")/emit_bytes("-9223372036854775809")/' compiler/elf.ache > $TMPD/ache-elf-trap8.ache
    sed 's/emit_mov_imm64(rax, 0xFFFFFFFE, 0x7FFFFFFF)/emit_mov_imm64(rax, 5, 0)/' compiler/elf.ache > $TMPD/ache-elf-trap9.ache
    sed 's/emit_lea_rip(rdx, str_r) \/\/ pad_left pad/emit_lea_rip(rdx, str_empty) \/\/ pad_left pad/' compiler/elf.ache > $TMPD/ache-elf-trap10.ache
    sed 's/emit_mov_imm32(rsi, 7) \/\/ pad_left width/emit_mov_imm(rsi, 4611686018427387904) \/\/ pad_left width/' compiler/elf.ache > $TMPD/ache-elf-trap11.ache
    sed 's/emit_mov_imm64(rax, 0xFFFFFFFF, 0xFFFFFFFF) \/\/ replace bound/emit_mov_imm64(rax, 5, 0) \/\/ replace bound/' compiler/elf.ache > $TMPD/ache-elf-trap12.ache
    sed 's/emit_mov_imm32(rdi, 3) \/\/ sleep demo/emit_mov_imm(rdi, -1) \/\/ sleep demo/' compiler/elf.ache > $TMPD/ache-elf-trap13.ache
    sed 's/emit_mov_imm32(rdx, 1) \/\/ index_of_from start/emit_mov_imm32(rdx, 5) \/\/ index_of_from start/' compiler/elf.ache > $TMPD/ache-elf-trap14.ache
    for spec in "trap0 division by zero" "trap1 division overflow" "trap2 shift count out of range" "trap3 out of memory" "trap4 byte index out of bounds" "trap5 slice out of bounds" "trap6 chr out of range" "trap7 parse_int: invalid integer" "trap8 parse_int: integer out of range" "trap9 repeat: result too large" "trap10 pad_left: empty pad" "trap11 pad_left: result too large" "trap12 replace: result too large" "trap13 sleep_ms: negative duration" "trap14 index_of_from out of bounds"; do
        set -- $spec; name=$1; shift; want="$*"
        ./seed/ache emit-c $TMPD/ache-elf-$name.ache > $TMPD/ache-elf-$name.c
        cc -O2 -Wall -Wextra -Werror -o $TMPD/ache-elf-$name $TMPD/ache-elf-$name.c
        $TMPD/ache-elf-$name $TMPD/ache-elf-$name.bin
        rc=0; $TMPD/ache-elf-$name.bin > /dev/null 2> $TMPD/ache-elf-$name.err || rc=$?
        err=$(cat $TMPD/ache-elf-$name.err) || { echo "FAIL elf $name err unreadable (rc=$?)"; exit 1; }
        [ $rc -eq 1 ] && [ "$err" = "$want" ] || { echo "FAIL elf $name rc=$rc err=$err"; exit 1; }
    done
fi
# Native subset bootstrap is opt-in (ACHE_NATIVE=1): it needs
# Linux x86-64, so the default suite stays portable. Opting in
# must never false-green: a SKIP, or any run without the
# fixed-point PASS line, fails here instead of passing.
# compiler/native/lower.ache lives in a subdirectory on purpose
# so the compiler/*.ache diff globs above never pick it up
# alone; this block is its only gate.
if [ "${ACHE_NATIVE:-}" = "1" ]; then
    rc=0; native_out=$(./tests/native.sh 2>&1) || rc=$?
    printf '%s\n' "$native_out"
    [ $rc -eq 0 ] || { echo "FAIL native suite (rc=$rc)"; exit 1; }
    printf '%s\n' "$native_out" | grep -Fxq 'PASS native fixed point: three identical generations' \
        && printf '%s\n' "$native_out" | grep -Fxq 'ALL NATIVE TESTS PASS' \
        || { echo "FAIL native suite skipped or incomplete (ACHE_NATIVE=1 requires Linux x86-64)"; exit 1; }
else
    echo "SKIP native suite (set ACHE_NATIVE=1 to run)"
fi
echo "ALL TESTS PASS"
