#!/bin/bash
# pipefail: a crashing producer must not hide behind a succeeding diff.
set -eo pipefail
# A hang is a failure, not a slow pass. timeout is GNU coreutils;
# where it is absent (stock macOS) the checks simply run unwrapped.
TO=""
command -v timeout > /dev/null 2>&1 && TO="timeout 30"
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
awk '/static int is_builtin_name/,/^}/' seed/ache.c | grep -o '"[a-z_][a-z_0-9]*"' | tr -d '"' | sort > /tmp/ache-names-seed.txt
awk '/fn is_reserved/,/^}/' compiler/check.ache | grep -o '"[a-z_][a-z_0-9]*"' | tr -d '"' | sort > /tmp/ache-names-check.txt
awk '/fn is_reserved/,/^}/' compiler/emit.ache | grep -o '"[a-z_][a-z_0-9]*"' | tr -d '"' | sort > /tmp/ache-names-emit.txt
diff /tmp/ache-names-seed.txt /tmp/ache-names-check.txt || { echo "FAIL builtin names drift: seed vs check.ache"; exit 1; }
diff /tmp/ache-names-seed.txt /tmp/ache-names-emit.txt || { echo "FAIL builtin names drift: seed vs emit.ache"; exit 1; }
[ -z "$(uniq -d /tmp/ache-names-seed.txt)" ] || { echo "FAIL duplicate builtin name"; exit 1; }
# Same drift guard for the global-initializer walk depth limit, which
# is also written three times (seed, check.ache, emit.ache): a long
# call chain from a global initializer must hit the same limit in all
# three, or emit rejects programs check accepts.
for f in seed/ache.c compiler/check.ache compiler/emit.ache; do
    grep -Eo 'init_depth > [0-9]+' "$f"
done > /tmp/ache-init-depth.txt
[ "$(sort -u /tmp/ache-init-depth.txt | wc -l)" -eq 1 ] && [ "$(wc -l < /tmp/ache-init-depth.txt)" -eq 3 ] || { echo "FAIL init_depth limit drift"; cat /tmp/ache-init-depth.txt; exit 1; }
# examples/vision/hello.ache is a lex/parse fixture only:
# check rejects it, and it must stay out of the runnable
# examples set. examples/hello.ache actually runs and is
# asserted below with the other runnable examples.
./seed/ache lex examples/vision/hello.ache | diff - tests/vision-hello.tokens
# the product lexer reads by looping: a pipe has no seekable
# size (ftell -1 used to become malloc(0) + SIZE_MAX fread), a
# directory is a read error, and a NUL byte is rejected
rm -f /tmp/ache-lexfifo; mkfifo /tmp/ache-lexfifo
printf 'fn main() { print(1) }\n' > /tmp/ache-lexfifo &
./seed/ache lex /tmp/ache-lexfifo > /tmp/ache-lex-pipe.tokens
grep -q '^EOF ' /tmp/ache-lex-pipe.tokens || { echo "FAIL ache lex pipe"; exit 1; }
rc=0; ./seed/ache lex examples > /dev/null 2>&1 || rc=$?
[ $rc -eq 2 ] || { echo "FAIL ache lex directory rc=$rc"; exit 1; }
printf 'fn main() {}\0garbage\n' > /tmp/ache-lexnul.ache
rc=0; ./seed/ache lex /tmp/ache-lexnul.ache > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL ache lex NUL rc=$rc"; exit 1; }
./seed/ache parse examples/vision/hello.ache | diff - tests/vision-hello.ast
expect_fail 1 "fixture hello accepted as runnable" ./seed/ache check examples/vision/hello.ache 2>/dev/null
./seed/ache parse examples/types.ache | diff - tests/types.ast
./seed/ache parse examples/match.ache | diff - tests/match.ast
printf 'let x = "unterminated\n' > /tmp/ache-bad.ache
expect_fail 1 "bad string" ./seed/ache lex /tmp/ache-bad.ache 2>/dev/null
printf 'fn main( { }\n' > /tmp/ache-bad3.ache
expect_fail 1 "bad syntax" ./seed/ache parse /tmp/ache-bad3.ache 2>/dev/null
./seed/ache emit-c examples/hello.ache > /tmp/ache-hello-ex.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-hello-ex /tmp/ache-hello-ex.c
/tmp/ache-hello-ex | diff - tests/hello.expected
./seed/ache emit-c examples/fib.ache > /tmp/ache-fib.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-fib /tmp/ache-fib.c
/tmp/ache-fib | diff - tests/fib.expected
./seed/ache emit-c examples/arrays.ache > /tmp/ache-arrays.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-arrays /tmp/ache-arrays.c
/tmp/ache-arrays | diff - tests/arrays.expected
./seed/ache emit-c examples/structs.ache > /tmp/ache-structs.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-structs /tmp/ache-structs.c
/tmp/ache-structs | diff - tests/structs.expected
./seed/ache emit-c examples/io.ache > /tmp/ache-io.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-io /tmp/ache-io.c
/tmp/ache-io 2>/dev/null | diff - tests/io.expected
./seed/ache emit-c examples/maps.ache > /tmp/ache-maps.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-maps /tmp/ache-maps.c
/tmp/ache-maps | diff - tests/maps.expected
./seed/ache emit-c examples/globals.ache > /tmp/ache-globals.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-globals /tmp/ache-globals.c
/tmp/ache-globals | diff - tests/globals.expected
./seed/ache emit-c examples/strings.ache > /tmp/ache-strings.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-strings /tmp/ache-strings.c
/tmp/ache-strings | diff - tests/strings.expected
./seed/ache emit-c examples/enums.ache > /tmp/ache-enums.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-enums /tmp/ache-enums.c
/tmp/ache-enums | diff - tests/enums.expected
./seed/ache emit-c examples/match.ache > /tmp/ache-match.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-match /tmp/ache-match.c
/tmp/ache-match | diff - tests/match.expected
./seed/ache emit-c examples/types.ache > /tmp/ache-types.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-types /tmp/ache-types.c
/tmp/ache-types | diff - tests/types.expected
./seed/ache pack examples/fib.ache /tmp/ache-fib.acheb > /dev/null
./seed/ache info /tmp/ache-fib.acheb > /dev/null
./seed/ache dump /tmp/ache-fib.acheb > /tmp/ache-dump.txt
./seed/ache parse examples/fib.ache | diff - /tmp/ache-dump.txt
cp /tmp/ache-fib.acheb /tmp/ache-renamed.txt
./seed/ache info /tmp/ache-renamed.txt > /dev/null
cp examples/fib.ache /tmp/ache-fake.acheb
expect_fail 1 "text accepted as module" ./seed/ache info /tmp/ache-fake.acheb 2>/dev/null
# the meta hash is standard FNV-1a 64, so outside tools can verify it:
# fnv1a64("fn main() { print(1) }\n") = 04b8b83fb22573fe
printf 'fn main() { print(1) }\n' > /tmp/ache-fnv.ache
./seed/ache pack /tmp/ache-fnv.ache /tmp/ache-fnv.acheb > /dev/null
./seed/ache info /tmp/ache-fnv.acheb | grep -q "source fnv1a64: 04b8b83fb22573fe" || { echo "FAIL meta hash is not standard FNV-1a"; exit 1; }
./seed/ache info /tmp/ache-fnv.acheb | grep -q "^  module version: 5$" || { echo "FAIL info module version"; exit 1; }
# a string table past one arena chunk: loading must not move earlier
# allocations out from under the pointers already handed out
{ printf 'fn main() { let a = "'; head -c 70000 /dev/zero | tr '\0' x; printf '"; let b = "tail"; print(len(a) + len(b)) }\n'; } > /tmp/ache-bigstr.ache
./seed/ache pack /tmp/ache-bigstr.ache /tmp/ache-bigstr.acheb > /dev/null
./seed/ache info /tmp/ache-bigstr.acheb > /dev/null
./seed/ache dump /tmp/ache-bigstr.acheb > /tmp/ache-bigstr.dump
./seed/ache parse /tmp/ache-bigstr.ache | diff - /tmp/ache-bigstr.dump
# corrupt modules fail cleanly with exit 1, never crash: section
# lengths that wrap past 2^64, a section count aliasing through
# 32 bits, and a varint with bits beyond 64
printf '\211\101\103\110\105\015\012\032\004\000\002\001\340\377\377\377\377\377\377\377\377\001\000\000\000\000\003\040\000\000\000\000' > /tmp/ache-wrap.acheb
rc=0; ./seed/ache info /tmp/ache-wrap.acheb 2>/dev/null || rc=$?
[ $rc -eq 1 ] || { echo "FAIL wrap section info rc=$rc"; exit 1; }
rc=0; ./seed/ache dump /tmp/ache-wrap.acheb 2>/dev/null || rc=$?
[ $rc -eq 1 ] || { echo "FAIL wrap section dump rc=$rc"; exit 1; }
printf '\211\101\103\110\105\015\012\032\004\000\201\200\200\200\020\000' > /tmp/ache-nsecalias.acheb
rc=0; ./seed/ache info /tmp/ache-nsecalias.acheb 2>/dev/null || rc=$?
[ $rc -eq 1 ] || { echo "FAIL nsec alias rc=$rc"; exit 1; }
printf '\211\101\103\110\105\015\012\032\004\000\001\001\377\377\377\377\377\377\377\377\377\177\000\000\000\000' > /tmp/ache-varintovf.acheb
rc=0; ./seed/ache info /tmp/ache-varintovf.acheb 2>/dev/null || rc=$?
[ $rc -eq 1 ] || { echo "FAIL varint overflow rc=$rc"; exit 1; }
# canonical form + diagnostics: a flipped section type byte (not
# CRC-covered) and a CRC mismatch both fail with exit 1, empty
# stdout, and a stderr diagnostic, for info exactly as for dump
cp /tmp/ache-fib.acheb /tmp/ache-typeflip.acheb
printf '\003' | dd of=/tmp/ache-typeflip.acheb bs=1 seek=11 conv=notrunc 2>/dev/null
cp /tmp/ache-fib.acheb /tmp/ache-crcflip.acheb
printf '\377' | dd of=/tmp/ache-crcflip.acheb bs=1 seek=$(($(wc -c < /tmp/ache-crcflip.acheb) - 1)) conv=notrunc 2>/dev/null
for f in /tmp/ache-typeflip.acheb /tmp/ache-crcflip.acheb; do
    for cmd in info dump; do
        rc=0; ./seed/ache $cmd $f > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
        [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && [ -s /tmp/ache-corrupt.err ] || { echo "FAIL corrupt module $cmd $f rc=$rc"; exit 1; }
    done
done
# CRC-correct but semantically corrupt modules: a bad AST node
# kind (250) and a meta node count (999) that disagrees with the
# tree (1 node) must fail for info exactly as for dump, with the
# specific diagnostic (not a CRC error). Tiny hand-built modules:
# strings=[00], one AST node, meta=hash0+count, CRCs precomputed
# into the section table.
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\006\334\233\313\005\003\011\070\044\016\221\000\372\000\000\000\000\000\000\000\000\000\000\000\000\000\001' > /tmp/ache-badkind.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\006\361\254\274\010\003\012\376\230\321\154\000\000\000\001\001\000\000\000\000\000\000\000\000\000\000\347\007' > /tmp/ache-badcount.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd /tmp/ache-badkind.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "bad node kind 250" /tmp/ache-corrupt.err || { echo "FAIL bad node kind $cmd rc=$rc"; exit 1; }
    rc=0; ./seed/ache $cmd /tmp/ache-badcount.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "node count mismatch" /tmp/ache-corrupt.err || { echo "FAIL node count $cmd rc=$rc"; exit 1; }
done
# the string table is validated before it is copied: pack interns
# node text, so entries are non-empty and unique, and a count the
# section is too short to hold is corrupt however good the CRCs are
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\200\002\345\156\001\006\260\235\247\021\003\011\070\044\016\221\002\001\141\001\141\000\000\001\001\001\000\000\000\000\000\000\000\000\000\001' > /tmp/ache-dupstr.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\201\052\074\140\001\006\163\316\212\072\003\011\070\044\016\221\002\000\002\141\142\000\000\001\001\002\000\000\000\000\000\000\000\000\000\001' > /tmp/ache-emptystr.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\003\014\136\151\151\001\006\361\254\274\010\003\011\070\044\016\221\300\204\075\000\000\001\001\000\000\000\000\000\000\000\000\000\000\001' > /tmp/ache-shortstrs.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd /tmp/ache-dupstr.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "duplicate string" /tmp/ache-corrupt.err || { echo "FAIL duplicate string $cmd rc=$rc"; exit 1; }
    rc=0; ./seed/ache $cmd /tmp/ache-emptystr.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "empty string" /tmp/ache-corrupt.err || { echo "FAIL empty string $cmd rc=$rc"; exit 1; }
    rc=0; ./seed/ache $cmd /tmp/ache-shortstrs.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "too short for its count" /tmp/ache-corrupt.err || { echo "FAIL short string table $cmd rc=$rc"; exit 1; }
done
# node fields are range-checked, not truncated into the int
# fields they are read back into: the root is a program, the
# flag is a mut bit set only on a let, positions are 1-based
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\006\124\177\340\303\003\011\070\044\016\221\000\001\000\001\001\000\000\000\000\000\000\000\000\000\000\001' > /tmp/ache-rootkind.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\012\031\211\334\231\003\011\070\044\016\221\000\000\200\200\200\200\020\001\001\000\000\000\000\000\000\000\000\000\000\001' > /tmp/ache-bigflag.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\006\101\205\334\065\003\011\070\044\016\221\000\000\001\001\001\000\000\000\000\000\000\000\000\000\000\001' > /tmp/ache-letflag.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\006\243\241\302\261\003\011\070\044\016\221\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\001' > /tmp/ache-zeroline.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\012\274\236\052\306\003\011\070\044\016\221\000\000\000\200\200\200\200\020\001\000\000\000\000\000\000\000\000\000\000\001' > /tmp/ache-bigline.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd /tmp/ache-rootkind.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "root node is not a program" /tmp/ache-corrupt.err || { echo "FAIL rootkind $cmd rc=$rc"; exit 1; }
    rc=0; ./seed/ache $cmd /tmp/ache-bigflag.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "bad node flag" /tmp/ache-corrupt.err || { echo "FAIL bigflag $cmd rc=$rc"; exit 1; }
    rc=0; ./seed/ache $cmd /tmp/ache-letflag.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "bad node flag" /tmp/ache-corrupt.err || { echo "FAIL letflag $cmd rc=$rc"; exit 1; }
    rc=0; ./seed/ache $cmd /tmp/ache-zeroline.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "node position out of range" /tmp/ache-corrupt.err || { echo "FAIL zeroline $cmd rc=$rc"; exit 1; }
    rc=0; ./seed/ache $cmd /tmp/ache-bigline.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "node position out of range" /tmp/ache-corrupt.err || { echo "FAIL bigline $cmd rc=$rc"; exit 1; }
done
# string ids appear in first-appearance order and every table
# entry is referenced: pack collects the table from the tree,
# so a jump ahead or a leftover entry is not its output
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\072\123\354\367\001\006\163\316\212\072\003\011\070\044\016\221\002\001\141\001\142\000\000\001\001\002\000\000\000\000\000\000\000\000\000\001' > /tmp/ache-strorder.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\072\123\354\367\001\022\165\300\242\111\003\011\024\105\000\177\002\001\141\001\142\000\000\001\001\000\001\005\000\001\001\001\001\022\000\001\001\001\000\000\000\000\000\000\000\000\000\003' > /tmp/ache-unrefstr.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd /tmp/ache-strorder.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "out of first-appearance order" /tmp/ache-corrupt.err || { echo "FAIL strorder $cmd rc=$rc"; exit 1; }
    rc=0; ./seed/ache $cmd /tmp/ache-unrefstr.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "unreferenced string" /tmp/ache-corrupt.err || { echo "FAIL unrefstr $cmd rc=$rc"; exit 1; }
done
# text presence is fixed by node kind: a program root carrying
# text and an ident without any are not trees pack could write
printf '\211\101\103\110\105\015\012\032\005\000\003\002\003\152\173\106\271\001\006\260\235\247\021\003\011\070\044\016\221\001\001\170\000\000\001\001\001\000\000\000\000\000\000\000\000\000\001' > /tmp/ache-roottext.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\014\144\034\173\322\003\011\202\165\007\010\000\000\000\001\001\000\001\022\000\001\001\000\000\000\000\000\000\000\000\000\000\002' > /tmp/ache-notext.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd /tmp/ache-roottext.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "bad node text (program)" /tmp/ache-corrupt.err || { echo "FAIL roottext $cmd rc=$rc"; exit 1; }
    rc=0; ./seed/ache $cmd /tmp/ache-notext.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "bad node text (ident)" /tmp/ache-corrupt.err || { echo "FAIL notext $cmd rc=$rc"; exit 1; }
done
# fixed-text kinds carry only the spellings the parser produces:
# a bool reading "yes", a nil or try with other text, and bin/un
# operators outside the grammar are not pack output
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\370\235\121\143\001\014\063\157\361\120\003\011\202\165\007\010\001\003\171\145\163\000\000\001\001\000\001\026\000\001\001\001\000\000\000\000\000\000\000\000\000\002' > /tmp/ache-boolyes.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\003\152\173\106\271\001\014\226\274\255\233\003\011\202\165\007\010\001\001\170\000\000\001\001\000\001\027\000\001\001\001\000\000\000\000\000\000\000\000\000\002' > /tmp/ache-nilx.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\003\152\173\106\271\001\014\056\214\250\206\003\011\202\165\007\010\001\001\170\000\000\001\001\000\001\020\000\001\001\001\000\000\000\000\000\000\000\000\000\002' > /tmp/ache-tryx.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\004\202\142\331\034\001\014\305\357\164\277\003\011\202\165\007\010\001\002\100\100\000\000\001\001\000\001\016\000\001\001\001\000\000\000\000\000\000\000\000\000\002' > /tmp/ache-binop.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\003\364\303\104\221\001\014\140\074\050\164\003\011\202\165\007\010\001\001\100\000\000\001\001\000\001\017\000\001\001\001\000\000\000\000\000\000\000\000\000\002' > /tmp/ache-unop.acheb
for spec in "boolyes bool" "nilx nil" "tryx try" "binop bin" "unop un"; do
    set -- $spec
    for cmd in info dump; do
        rc=0; ./seed/ache $cmd /tmp/ache-$1.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
        [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "bad node text ($2)" /tmp/ache-corrupt.err || { echo "FAIL $1 $cmd rc=$rc"; exit 1; }
    done
done
# no string table entry contains a NUL byte: the lexer rejects
# NUL anywhere in source, so pack never interns one
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\040\320\136\003\001\014\235\035\145\326\003\011\202\165\007\010\001\003\141\000\142\000\000\001\001\000\001\025\000\001\001\001\000\000\000\000\000\000\000\000\000\002' > /tmp/ache-nulstr.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd /tmp/ache-nulstr.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "NUL byte in string table" /tmp/ache-corrupt.err || { echo "FAIL nulstr $cmd rc=$rc"; exit 1; }
done
# only the root is a program node: a nested program child is not
# a tree pack could write
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\014\364\277\145\234\003\011\202\165\007\010\000\000\000\001\001\000\001\000\000\001\001\000\000\000\000\000\000\000\000\000\000\002' > /tmp/ache-nestedprog.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd /tmp/ache-nestedprog.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "nested program node" /tmp/ache-corrupt.err || { echo "FAIL nestedprog $cmd rc=$rc"; exit 1; }
done
# child count and child kinds are fixed by the grammar: a bin
# with no operands, a fn with no body, a let with two
# initializers, a block at program level, a use of a literal,
# and a leaf carrying a child are not trees pack could write
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\361\062\033\353\001\022\126\121\233\026\003\011\024\105\000\177\002\001\170\001\053\000\000\001\001\000\001\005\000\001\001\001\001\016\000\001\001\002\000\000\000\000\000\000\000\000\000\003' > /tmp/ache-binshape.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\006\276\306\162\021\001\014\276\057\266\310\003\011\202\165\007\010\001\004\155\141\151\156\000\000\001\001\000\001\002\000\001\001\001\000\000\000\000\000\000\000\000\000\002' > /tmp/ache-fnshape.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\007\113\065\243\342\001\030\055\273\340\044\003\011\267\320\144\341\003\001\170\001\061\001\062\000\000\001\001\000\001\005\000\001\001\001\002\023\000\001\001\002\000\023\000\001\001\003\000\000\000\000\000\000\000\000\000\004' > /tmp/ache-letshape.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\014\342\375\364\007\003\011\202\165\007\010\000\000\000\001\001\000\001\004\000\001\001\000\000\000\000\000\000\000\000\000\000\002' > /tmp/ache-progshape.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\003\136\202\106\266\001\022\061\050\122\115\003\011\024\105\000\177\001\001\061\000\000\001\001\000\001\001\000\001\001\000\001\023\000\001\001\001\000\000\000\000\000\000\000\000\000\003' > /tmp/ache-useshape.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\007\123\255\255\003\001\030\362\017\001\364\003\011\267\320\144\341\003\001\170\001\061\001\171\000\000\001\001\000\001\005\000\001\001\001\001\023\000\001\001\002\001\022\000\001\001\003\000\000\000\000\000\000\000\000\000\004' > /tmp/ache-intshape.acheb
for spec in "binshape bin" "fnshape fn" "letshape let" "progshape program" "useshape use" "intshape int"; do
    set -- $spec
    for cmd in info dump; do
        rc=0; ./seed/ache $cmd /tmp/ache-$1.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
        [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "bad node shape ($2)" /tmp/ache-corrupt.err || { echo "FAIL $1 $cmd rc=$rc"; exit 1; }
    done
done
# name texts are identifiers the lexer could have produced,
# never keywords; the param reading "->" is only the fn
# return-type marker, just before the body, carrying its type:
# a fn named "ab d" or "else", a struct field named "->", an
# early "->" param, and a "->" with no type are not pack output
printf '\211\101\103\110\105\015\012\032\005\000\003\002\006\015\332\214\230\001\022\075\371\256\361\003\011\024\105\000\177\001\004\141\142\040\144\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\000\000\000\000\000\000\000\000\000\003' > /tmp/ache-badname.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\006\121\136\341\373\001\022\075\371\256\361\003\011\024\105\000\177\001\004\145\154\163\145\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\000\000\000\000\000\000\000\000\000\003' > /tmp/ache-kwname.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\012\170\236\166\017\001\030\034\307\103\312\003\011\267\320\144\341\003\001\123\002\055\076\003\151\156\164\000\000\001\001\000\001\031\000\001\001\001\001\003\000\001\001\002\001\022\000\001\001\003\000\000\000\000\000\000\000\000\000\004' > /tmp/ache-arrowstruct.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\017\311\201\067\063\001\044\341\247\356\027\003\011\233\261\152\017\004\004\155\141\151\156\002\055\076\003\151\156\164\001\170\000\000\001\001\000\001\002\000\001\001\001\003\003\000\001\001\002\001\022\000\001\001\003\000\003\000\001\001\004\000\004\000\001\001\000\000\000\000\000\000\000\000\000\000\006' > /tmp/ache-arrowearly.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\011\056\305\150\310\001\030\125\075\050\374\003\011\267\320\144\341\002\004\155\141\151\156\002\055\076\000\000\001\001\000\001\002\000\001\001\001\002\003\000\001\001\002\000\004\000\001\001\000\000\000\000\000\000\000\000\000\000\004' > /tmp/ache-arrownotype.acheb
for spec in "badname bad node text (fn)" "kwname bad node text (fn)" "arrowstruct bad node shape (struct)" "arrowearly bad node shape (fn)" "arrownotype bad node shape (fn)"; do
    set -- $spec; name=$1; shift
    for cmd in info dump; do
        rc=0; ./seed/ache $cmd /tmp/ache-$name.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
        [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -qF "$*" /tmp/ache-corrupt.err || { echo "FAIL $name $cmd rc=$rc"; exit 1; }
    done
done
# literal texts are the lexer's token spellings: an int reading
# "abc" or "0x_" (no hex digit), a float reading "1" or "1e+",
# and a string without quotes or ending in an escaped quote are
# not pack output; real hex/underscore/float/escape spellings are
printf '\211\101\103\110\105\015\012\032\005\000\003\002\012\374\273\225\015\001\036\037\037\244\122\003\011\041\340\143\226\002\004\155\141\151\156\003\141\142\143\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\023\000\001\001\002\000\000\000\000\000\000\000\000\000\005' > /tmp/ache-intabc.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\012\047\171\251\377\001\036\037\037\244\122\003\011\041\340\143\226\002\004\155\141\151\156\003\060\170\137\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\023\000\001\001\002\000\000\000\000\000\000\000\000\000\005' > /tmp/ache-inthexempty.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\010\246\321\322\217\001\036\247\057\241\117\003\011\041\340\143\226\002\004\155\141\151\156\001\061\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\024\000\001\001\002\000\000\000\000\000\000\000\000\000\005' > /tmp/ache-floatint.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\012\051\312\157\126\001\036\247\057\241\117\003\011\041\340\143\226\002\004\155\141\151\156\003\061\145\053\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\024\000\001\001\002\000\000\000\000\000\000\000\000\000\005' > /tmp/ache-floatexpempty.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\017\257\076\126\153\001\036\002\374\375\204\003\011\041\340\143\226\002\004\155\141\151\156\010\156\157\161\165\157\164\145\163\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\025\000\001\001\002\000\000\000\000\000\000\000\000\000\005' > /tmp/ache-strnoq.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\012\036\342\127\077\001\036\002\374\375\204\003\011\041\340\143\226\002\004\155\141\151\156\003\042\134\042\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\025\000\001\001\002\000\000\000\000\000\000\000\000\000\005' > /tmp/ache-strunterm.acheb
for spec in "intabc int" "inthexempty int" "floatint float" "floatexpempty float" "strnoq string" "strunterm string"; do
    set -- $spec
    for cmd in info dump; do
        rc=0; ./seed/ache $cmd /tmp/ache-$1.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
        [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "bad node text ($2)" /tmp/ache-corrupt.err || { echo "FAIL $1 $cmd rc=$rc"; exit 1; }
    done
done
# literal values fit the checker's range too: an int past
# INT64_MAX (bare 2^63 included; only a unary minus may carry
# that magnitude), a hex int past it, and floats overflowing
# to inf or underflowing a nonzero literal to zero are not
# pack output either
printf '\211\101\103\110\105\015\012\032\005\000\003\002\040\205\255\012\253\001\052\246\100\132\273\003\011\326\010\152\023\003\004\155\141\151\156\005\160\162\151\156\164\023\071\071\071\071\071\071\071\071\071\071\071\071\071\071\071\071\071\071\071\000\000\001\001\000\001\002\000\001\010\001\001\004\000\001\015\000\001\012\000\001\015\000\001\013\000\001\023\000\002\022\000\001\022\002\000\023\000\001\046\003\000\325\227\256\002\110\077\031\265\007' > /tmp/ache-intbig.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\040\375\077\134\233\001\052\246\100\132\273\003\011\326\010\152\023\003\004\155\141\151\156\005\160\162\151\156\164\023\071\062\062\063\063\067\062\060\063\066\070\065\064\067\067\065\070\060\070\000\000\001\001\000\001\002\000\001\010\001\001\004\000\001\015\000\001\012\000\001\015\000\001\013\000\001\023\000\002\022\000\001\022\002\000\023\000\001\046\003\000\325\227\256\002\110\077\031\265\007' > /tmp/ache-intminbare.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\037\232\321\030\216\001\052\377\376\034\271\003\011\357\155\046\035\003\004\155\141\151\156\005\160\162\151\156\164\022\060\170\146\146\146\146\146\146\146\146\146\146\146\146\146\146\146\146\000\000\001\001\000\001\002\000\001\010\001\001\004\000\001\015\000\001\012\000\001\015\000\001\013\000\001\023\000\002\022\000\001\022\002\000\023\000\001\045\003\000\026\311\343\373\125\200\261\164\007' > /tmp/ache-hexbig.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\024\004\365\126\343\001\052\352\154\056\213\003\011\214\211\231\274\003\004\155\141\151\156\005\160\162\151\156\164\007\071\056\065\145\063\060\070\000\000\001\001\000\001\002\000\001\010\001\001\004\000\001\015\000\001\012\000\001\015\000\001\013\000\001\023\000\002\022\000\001\022\002\000\024\000\001\032\003\000\373\264\247\060\377\301\154\076\007' > /tmp/ache-floatinf.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\025\057\276\111\132\001\052\335\006\354\212\003\011\135\204\247\041\003\004\155\141\151\156\005\160\162\151\156\164\010\061\056\065\145\055\063\071\070\000\000\001\001\000\001\002\000\001\010\001\001\004\000\001\015\000\001\012\000\001\015\000\001\013\000\001\023\000\002\022\000\001\022\002\000\024\000\001\033\003\000\112\375\327\327\210\074\073\163\007' > /tmp/ache-floatzero.acheb
for spec in "intbig int" "intminbare int" "hexbig int" "floatinf float" "floatzero float"; do
    set -- $spec
    for cmd in info dump; do
        rc=0; ./seed/ache $cmd /tmp/ache-$1.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
        [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "bad node text ($2)" /tmp/ache-corrupt.err || { echo "FAIL $1 $cmd rc=$rc"; exit 1; }
    done
done
printf 'fn main() { print(-9223372036854775808) }\n' > /tmp/ache-intmin.ache
./seed/ache pack /tmp/ache-intmin.ache /tmp/ache-intmin.acheb > /dev/null
./seed/ache info /tmp/ache-intmin.acheb > /dev/null
printf 'fn main() { print(0x1F + 1_000) print(1.5e3) print("a\\nb") }\n' > /tmp/ache-lits.ache
./seed/ache pack /tmp/ache-lits.ache /tmp/ache-lits.acheb > /dev/null
./seed/ache info /tmp/ache-lits.acheb > /dev/null
# a struct field always carries its type ident (enum variants
# and fn params may have none): a field param with no type
# child is not a tree pack could write
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\276\233\141\055\001\022\365\342\027\243\003\011\024\105\000\177\002\001\123\001\170\000\000\001\001\000\001\031\000\001\001\001\001\003\000\001\001\002\000\000\000\000\000\000\000\000\000\003' > /tmp/ache-structnotype.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd /tmp/ache-structnotype.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "bad node shape (struct)" /tmp/ache-corrupt.err || { echo "FAIL structnotype $cmd rc=$rc"; exit 1; }
done
printf 'struct P { x: int }\nenum E { A, B(int) }\nfn f(a: int, b: int) -> int { return b }\nfn main() { print(f(1, 2)) }\n' > /tmp/ache-shapes.ache
./seed/ache pack /tmp/ache-shapes.ache /tmp/ache-shapes.acheb > /dev/null
./seed/ache info /tmp/ache-shapes.acheb > /dev/null
# "?." only ever sits inside a field node (a?.b): a bare try
# "?." as a let initializer is not pack output, while the
# field-wrapped form loads
printf '\211\101\103\110\105\015\012\032\005\000\003\002\010\140\354\136\151\001\030\002\335\237\203\003\011\267\320\144\341\003\001\170\002\077\056\001\141\000\000\001\001\000\001\005\000\001\001\001\001\020\000\001\001\002\001\022\000\001\001\003\000\000\000\000\000\000\000\000\000\004' > /tmp/ache-trydotbare.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\012\175\103\021\242\001\036\224\064\045\140\003\011\041\340\143\226\004\001\170\001\142\002\077\056\001\141\000\000\001\001\000\001\005\000\001\001\001\001\014\000\001\001\002\001\020\000\001\001\003\001\022\000\001\001\004\000\000\000\000\000\000\000\000\000\005' > /tmp/ache-trydotfield.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd /tmp/ache-trydotbare.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "bad node shape (let)" /tmp/ache-corrupt.err || { echo "FAIL trydotbare $cmd rc=$rc"; exit 1; }
done
./seed/ache info /tmp/ache-trydotfield.acheb > /dev/null
# a range ".." is only ever a for iterable: a bare range as a
# let initializer and a range nested in another range's bound
# are not pack output, while the for form loads
printf '\211\101\103\110\105\015\012\032\005\000\003\002\017\267\366\277\144\001\052\226\072\376\213\003\011\015\201\155\170\005\004\155\141\151\156\001\170\002\056\056\001\061\001\063\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\005\000\001\001\002\001\016\000\001\001\003\002\023\000\001\001\004\000\023\000\001\001\005\000\000\000\000\000\000\000\000\000\007' > /tmp/ache-rangelet.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\021\226\164\275\127\001\074\273\373\151\212\003\011\260\375\334\006\006\004\155\141\151\156\001\151\002\056\056\001\060\001\063\001\065\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\007\000\001\001\002\002\016\000\001\001\003\002\016\000\001\001\003\002\023\000\001\001\004\000\023\000\001\001\005\000\023\000\001\001\006\000\004\000\001\001\000\000\000\000\000\000\000\000\000\000\012' > /tmp/ache-rangenested.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd /tmp/ache-rangelet.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "bad node shape (let)" /tmp/ache-corrupt.err || { echo "FAIL rangelet $cmd rc=$rc"; exit 1; }
    rc=0; ./seed/ache $cmd /tmp/ache-rangenested.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "bad node shape (bin)" /tmp/ache-corrupt.err || { echo "FAIL rangenested $cmd rc=$rc"; exit 1; }
done
printf 'fn main() { for i in 0..3 { print(i) } }\n' > /tmp/ache-rangefor.ache
./seed/ache pack /tmp/ache-rangefor.ache /tmp/ache-rangefor.acheb > /dev/null
./seed/ache info /tmp/ache-rangefor.acheb > /dev/null
# an assignment target is an ident or a field/index chain rooted
# at one: 1 = 2 and f().x += 1 are not pack output, while a
# deep chain target loads
printf '\211\101\103\110\105\015\012\032\005\000\003\002\014\014\077\022\155\001\052\375\236\364\054\003\011\015\201\155\170\004\004\155\141\151\156\001\075\001\061\001\062\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\016\000\001\001\002\002\023\000\001\001\003\000\023\000\001\001\004\000\000\000\000\000\000\000\000\000\007' > /tmp/ache-assignlit.acheb
printf '\211\101\103\110\105\015\012\032\005\000\003\002\017\175\077\344\036\001\066\163\165\073\074\003\011\012\254\325\237\005\004\155\141\151\156\002\053\075\001\170\001\146\001\061\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\016\000\001\001\002\002\014\000\001\001\003\001\013\000\001\001\000\001\022\000\001\001\004\000\023\000\001\001\005\000\000\000\000\000\000\000\000\000\011' > /tmp/ache-assigncallbase.acheb
for cmd in info dump; do
    for f in assignlit assigncallbase; do
        rc=0; ./seed/ache $cmd /tmp/ache-$f.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
        [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "bad node shape (bin)" /tmp/ache-corrupt.err || { echo "FAIL $f $cmd rc=$rc"; exit 1; }
    done
done
printf 'struct P { x: int }\nstruct Q { p: P }\nfn main() { let mut a = Q(P(1)) a.p.x += 2 print(a.p.x) }\n' > /tmp/ache-assignchain.ache
./seed/ache pack /tmp/ache-assignchain.ache /tmp/ache-assignchain.acheb > /dev/null
./seed/ache info /tmp/ache-assignchain.acheb > /dev/null
# a wildcard match arm is last: match 1 { _ => 1, 1 => 2 } is
# not pack output, while the same arms with _ last load fine
printf '\211\101\103\110\105\015\012\032\005\000\003\002\022\205\123\217\015\001\124\212\001\014\150\003\011\251\071\261\001\005\004\155\141\151\156\005\160\162\151\156\164\001\061\001\137\001\062\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\013\000\001\001\000\002\022\000\001\001\002\000\033\000\001\001\000\003\023\000\001\001\003\000\034\000\001\001\000\002\022\000\001\001\004\000\023\000\001\001\003\000\034\000\001\001\000\002\023\000\001\001\003\000\023\000\001\001\005\000\000\000\000\000\000\000\000\000\016' > /tmp/ache-wildnotlast.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd /tmp/ache-wildnotlast.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "bad node shape (match)" /tmp/ache-corrupt.err || { echo "FAIL wildnotlast $cmd rc=$rc"; exit 1; }
done
printf 'fn main() { print(match 1 { 1 => 10, _ => 20 }) }\n' > /tmp/ache-wildlast.ache
./seed/ache pack /tmp/ache-wildlast.ache /tmp/ache-wildlast.acheb > /dev/null
./seed/ache info /tmp/ache-wildlast.acheb > /dev/null
# varints must be canonical (shortest form): a section count of 3
# spelled 0x83 0x00 is corrupt for info and dump alike
# rebuild with the extra byte inserted after the header
{ head -c 10 /tmp/ache-fib.acheb; printf '\203\000'; tail -c +12 /tmp/ache-fib.acheb; } > /tmp/ache-padvarint.acheb
for cmd in info dump; do
    rc=0; ./seed/ache $cmd /tmp/ache-padvarint.acheb > /tmp/ache-corrupt.out 2> /tmp/ache-corrupt.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-corrupt.out ] && grep -q "non-canonical varint" /tmp/ache-corrupt.err || { echo "FAIL padvarint $cmd rc=$rc"; exit 1; }
done
# many shallow unary ops must not trip the nesting limit
{ echo 'fn main() {'; i=0; while [ $i -lt 300 ]; do echo '    print(-1)'; i=$((i+1)); done; echo '}'; } > /tmp/ache-unary.ache
./seed/ache parse /tmp/ache-unary.ache > /dev/null
# compiler written in Ache: lexer and parser must match the seed exactly
# (the fixture is named explicitly: examples/*.ache is the
# runnable set and must not sweep it in, but its lex/parse
# differential coverage stays)
./seed/ache emit-c compiler/lex.ache > /tmp/ache-lex.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-lex /tmp/ache-lex.c
./seed/ache emit-c compiler/parse.ache > /tmp/ache-parse.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-parse /tmp/ache-parse.c
for f in examples/*.ache examples/vision/hello.ache compiler/*.ache; do
    ./seed/ache lex "$f" > /tmp/ache-seed.tokens
    /tmp/ache-lex "$f" > /tmp/ache-self.tokens
    diff /tmp/ache-seed.tokens /tmp/ache-self.tokens
    ./seed/ache parse "$f" > /tmp/ache-seed.ast
    /tmp/ache-parse "$f" > /tmp/ache-self.ast
    diff /tmp/ache-seed.ast /tmp/ache-self.ast
done
expect_fail 1 "ache parser accepted bad syntax" /tmp/ache-parse /tmp/ache-bad3.ache 2>/dev/null
printf 'fn main() { print("a\\"b\\\\c") }\n' > /tmp/ache-esc.ache
./seed/ache parse /tmp/ache-esc.ache > /tmp/ache-seed.ast
/tmp/ache-parse /tmp/ache-esc.ache > /tmp/ache-self.ast
diff /tmp/ache-seed.ast /tmp/ache-self.ast
# a raw newline inside a string is unterminated, in seed and Ache alike
printf 'fn main() { print("a\nb") }\n' > /tmp/ache-rawnl.ache
expect_fail 1 "ache parser accepted raw newline in string" /tmp/ache-parse /tmp/ache-rawnl.ache 2>/dev/null
expect_fail 1 "ache lexer accepted raw newline in string" /tmp/ache-lex /tmp/ache-rawnl.ache > /dev/null 2>&1
# only \n \t \r \\ \" are valid escapes: anything else is a lex error
# in seed and Ache alike, never passed through to the generated C
printf 'fn main() { print("a\\qb") }\n' > /tmp/ache-badesc.ache
expect_fail 1 "seed lexer accepted bad escape" ./seed/ache lex /tmp/ache-badesc.ache > /dev/null 2>&1
expect_fail 1 "ache lexer accepted bad escape" /tmp/ache-lex /tmp/ache-badesc.ache > /dev/null 2>&1
expect_fail 1 "ache parser accepted bad escape" /tmp/ache-parse /tmp/ache-badesc.ache > /dev/null 2>&1
# CR is a line terminator, not plain whitespace: a // comment ended
# by CR alone must not swallow the rest of the program, and LF, CR
# and CRLF (counted once) all give the same tokens, diagnostics and
# line numbers in seed and Ache lexer/parser alike
printf '// comment\r fn main() { print(42) }\r' > /tmp/ache-crcomment.ache
./seed/ache lex /tmp/ache-crcomment.ache > /tmp/ache-seed.tokens 2> /tmp/ache-seed.err
[ ! -s /tmp/ache-seed.err ] || { echo "FAIL CR comment stderr not empty"; exit 1; }
printf 'KW 2:2 fn\nIDENT 2:5 main\nOP 2:9 (\nOP 2:10 )\nOP 2:12 {\nIDENT 2:14 print\nOP 2:19 (\nINT 2:20 42\nOP 2:22 )\nOP 2:24 }\nEOF 3:1 \n' | diff - /tmp/ache-seed.tokens
/tmp/ache-lex /tmp/ache-crcomment.ache > /tmp/ache-self.tokens 2> /tmp/ache-self.err
diff /tmp/ache-seed.tokens /tmp/ache-self.tokens
diff /tmp/ache-seed.err /tmp/ache-self.err
./seed/ache parse /tmp/ache-crcomment.ache > /tmp/ache-seed.ast 2> /tmp/ache-seed.err
/tmp/ache-parse /tmp/ache-crcomment.ache > /tmp/ache-self.ast 2> /tmp/ache-self.err
diff /tmp/ache-seed.ast /tmp/ache-self.ast
diff /tmp/ache-seed.err /tmp/ache-self.err
# a CR-only program lexes exactly like its LF and CRLF spellings
# (CRLF is one terminator, never two lines) and runs
printf 'fn main() {\r print(42)\r}\r' > /tmp/ache-cronly.ache
printf 'fn main() {\n print(42)\n}\n' > /tmp/ache-lfonly.ache
printf 'fn main() {\r\n print(42)\r\n}\r\n' > /tmp/ache-crlf.ache
./seed/ache lex /tmp/ache-cronly.ache > /tmp/ache-cr.tokens 2> /tmp/ache-seed.err
[ ! -s /tmp/ache-seed.err ] || { echo "FAIL CR-only stderr not empty"; exit 1; }
printf 'KW 1:1 fn\nIDENT 1:4 main\nOP 1:8 (\nOP 1:9 )\nOP 1:11 {\nIDENT 2:2 print\nOP 2:7 (\nINT 2:8 42\nOP 2:10 )\nOP 3:1 }\nEOF 4:1 \n' | diff - /tmp/ache-cr.tokens
./seed/ache lex /tmp/ache-lfonly.ache | diff - /tmp/ache-cr.tokens
./seed/ache lex /tmp/ache-crlf.ache | diff - /tmp/ache-cr.tokens
/tmp/ache-lex /tmp/ache-cronly.ache | diff - /tmp/ache-cr.tokens
/tmp/ache-lex /tmp/ache-crlf.ache | diff - /tmp/ache-cr.tokens
./seed/ache emit-c /tmp/ache-cronly.ache > /tmp/ache-cronly.c 2> /tmp/ache-seed.err
[ ! -s /tmp/ache-seed.err ] || { echo "FAIL CR-only emit stderr not empty"; exit 1; }
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-cronly /tmp/ache-cronly.c
[ "$(/tmp/ache-cronly 2> /tmp/ache-cronly.err)" = "42" ] && [ ! -s /tmp/ache-cronly.err ] || { echo "FAIL CR-only program output"; exit 1; }
./seed/ache emit-c /tmp/ache-crcomment.ache > /tmp/ache-crcomment.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-crcomment /tmp/ache-crcomment.c
[ "$(/tmp/ache-crcomment)" = "42" ] || { echo "FAIL CR comment program output"; exit 1; }
# diagnostics after CR, CRLF and mixed terminators name the same
# line:col in seed and Ache alike, exit 1, nothing on stdout
printf 'fn main() {\r print(@)\r}\r' > /tmp/ache-crdiag.ache
printf 'fn main() {\r\n print(@)\r\n}\r\n' > /tmp/ache-crlfdiag.ache
printf '// c\r// d\r\nfn main() { print(@) }\n' > /tmp/ache-mixdiag.ache
printf '\r\r\n\nfn main() { print(@) }' > /tmp/ache-linesdiag.ache
for spec in 'crdiag 2:8' 'crlfdiag 2:8' 'mixdiag 3:19' 'linesdiag 4:19'; do
    set -- $spec
    se=0; ./seed/ache lex /tmp/ache-$1.ache > /tmp/ache-seed.out 2> /tmp/ache-seed.err || se=$?
    ee=0; /tmp/ache-lex /tmp/ache-$1.ache > /tmp/ache-self.out 2> /tmp/ache-self.err || ee=$?
    [ $se -eq 1 ] && [ $ee -eq 1 ] || { echo "FAIL $1 exit ($se/$ee)"; exit 1; }
    [ ! -s /tmp/ache-seed.out ] && [ ! -s /tmp/ache-self.out ] || { echo "FAIL $1 stdout not empty"; exit 1; }
    printf "error $2 unexpected character '@'\n" | diff - /tmp/ache-seed.err
    diff /tmp/ache-seed.err /tmp/ache-self.err
done
# inside a string a raw CR stays data (the \\r escape spells the
# same byte): it neither terminates the string nor advances the
# line, only the column, in seed and Ache alike. A raw CRLF still
# hits the LF and is unterminated, and a backslash before a raw
# CR is an invalid escape, not a line continuation.
printf 'fn main() { print("a\rb") }\r' > /tmp/ache-crstring.ache
./seed/ache lex /tmp/ache-crstring.ache > /tmp/ache-seed.tokens 2> /tmp/ache-seed.err
[ ! -s /tmp/ache-seed.err ] || { echo "FAIL CR string stderr not empty"; exit 1; }
grep -qx 'STRING 1:19 "a\\x0db"' /tmp/ache-seed.tokens || { echo "FAIL CR string token"; cat /tmp/ache-seed.tokens; exit 1; }
grep -qx 'EOF 2:1 ' /tmp/ache-seed.tokens || { echo "FAIL CR string EOF position"; cat /tmp/ache-seed.tokens; exit 1; }
/tmp/ache-lex /tmp/ache-crstring.ache > /tmp/ache-self.tokens 2> /tmp/ache-self.err
diff /tmp/ache-seed.tokens /tmp/ache-self.tokens
diff /tmp/ache-seed.err /tmp/ache-self.err
printf 'fn main() { print("a\r\nb") }\n' > /tmp/ache-rawcrlf.ache
se=0; ./seed/ache lex /tmp/ache-rawcrlf.ache > /tmp/ache-seed.out 2> /tmp/ache-seed.err || se=$?
ee=0; /tmp/ache-lex /tmp/ache-rawcrlf.ache > /tmp/ache-self.out 2> /tmp/ache-self.err || ee=$?
[ $se -eq 1 ] && [ $ee -eq 1 ] || { echo "FAIL rawcrlf exit ($se/$ee)"; exit 1; }
[ ! -s /tmp/ache-seed.out ] && [ ! -s /tmp/ache-self.out ] || { echo "FAIL rawcrlf stdout not empty"; exit 1; }
printf 'error 1:19 unterminated string\n' | diff - /tmp/ache-seed.err
diff /tmp/ache-seed.err /tmp/ache-self.err
printf 'fn main() { print("a\\\rb") }\n' > /tmp/ache-bscr.ache
se=0; ./seed/ache lex /tmp/ache-bscr.ache > /tmp/ache-seed.out 2> /tmp/ache-seed.err || se=$?
ee=0; /tmp/ache-lex /tmp/ache-bscr.ache > /tmp/ache-self.out 2> /tmp/ache-self.err || ee=$?
[ $se -eq 1 ] && [ $ee -eq 1 ] || { echo "FAIL bscr exit ($se/$ee)"; exit 1; }
[ ! -s /tmp/ache-seed.out ] && [ ! -s /tmp/ache-self.out ] || { echo "FAIL bscr stdout not empty"; exit 1; }
printf '%s\n' "error 1:21 invalid escape sequence '\\\\x0d'" | diff - /tmp/ache-seed.err
diff /tmp/ache-seed.err /tmp/ache-self.err
# a UTF-8 BOM is skipped, and characters outside the operator whitelist
# are lex errors: seed and Ache lexer agree on stdout, stderr and exit
printf '\357\273\277fn main() { print(1) }\n' > /tmp/ache-bom.ache
./seed/ache lex /tmp/ache-bom.ache > /tmp/ache-seed.tokens
/tmp/ache-lex /tmp/ache-bom.ache > /tmp/ache-self.tokens
diff /tmp/ache-seed.tokens /tmp/ache-self.tokens
for bad in '@' '$' '#' '`' '\\'; do
    printf 'fn main() { print(%s) }\n' "$bad" > /tmp/ache-badchar.ache
    se=0; ./seed/ache lex /tmp/ache-badchar.ache > /tmp/ache-seed.out 2> /tmp/ache-seed.err || se=$?
    ee=0; /tmp/ache-lex /tmp/ache-badchar.ache > /tmp/ache-self.out 2> /tmp/ache-self.err || ee=$?
    [ $se -eq 1 ] && [ $ee -eq 1 ] || { echo "FAIL bad char exit: $bad ($se/$ee)"; exit 1; }
    [ ! -s /tmp/ache-seed.out ] && [ ! -s /tmp/ache-self.out ] || { echo "FAIL bad char stdout not empty: $bad"; exit 1; }
    diff /tmp/ache-seed.err /tmp/ache-self.err
done
# control bytes in source text are escaped at display time: a
# string literal can hold ESC/BEL/DEL, and lex/parse/dump output
# or a diagnostic quoting the token must not hand them raw to
# the terminal (OSC 52 clipboard writes included). Seed and
# Ache tools agree byte for byte; the string value is untouched.
printf 'fn main() { print("A\033]52;c;aGVsbG8=\007B\177C") }\n' > /tmp/ache-ctrl.ache
./seed/ache lex /tmp/ache-ctrl.ache > /tmp/ache-seed.tokens
/tmp/ache-lex /tmp/ache-ctrl.ache > /tmp/ache-self.tokens
diff /tmp/ache-seed.tokens /tmp/ache-self.tokens
grep -qF 'A\x1b]52;c;aGVsbG8=\x07B\x7fC' /tmp/ache-seed.tokens || { echo "FAIL lex control bytes not escaped"; exit 1; }
if grep -q "$(printf '\033')" /tmp/ache-seed.tokens; then echo "FAIL lex raw ESC"; exit 1; fi
./seed/ache parse /tmp/ache-ctrl.ache > /tmp/ache-seed.ast
/tmp/ache-parse /tmp/ache-ctrl.ache > /tmp/ache-self.ast
diff /tmp/ache-seed.ast /tmp/ache-self.ast
if grep -q "$(printf '\033')" /tmp/ache-seed.ast; then echo "FAIL parse raw ESC"; exit 1; fi
./seed/ache pack /tmp/ache-ctrl.ache /tmp/ache-ctrl.acheb > /dev/null
./seed/ache dump /tmp/ache-ctrl.acheb > /tmp/ache-ctrl.dump
diff /tmp/ache-seed.ast /tmp/ache-ctrl.dump
printf 'fn main("A\033[31m") { }\n' > /tmp/ache-ctrl2.ache
se=0; ./seed/ache parse /tmp/ache-ctrl2.ache > /dev/null 2> /tmp/ache-seed.err || se=$?
ee=0; /tmp/ache-parse /tmp/ache-ctrl2.ache > /dev/null 2> /tmp/ache-self.err || ee=$?
[ $se -eq 1 ] && [ $ee -eq 1 ] || { echo "FAIL ctrl die exit ($se/$ee)"; exit 1; }
diff /tmp/ache-seed.err /tmp/ache-self.err
grep -qF 'A\x1b[31m' /tmp/ache-seed.err || { echo "FAIL die control bytes not escaped"; exit 1; }
printf 'fn main() { \033 }\n' > /tmp/ache-ctrl3.ache
se=0; ./seed/ache lex /tmp/ache-ctrl3.ache > /dev/null 2> /tmp/ache-seed.err || se=$?
ee=0; /tmp/ache-lex /tmp/ache-ctrl3.ache > /dev/null 2> /tmp/ache-self.err || ee=$?
[ $se -eq 1 ] && [ $ee -eq 1 ] || { echo "FAIL ctrl bad char exit ($se/$ee)"; exit 1; }
diff /tmp/ache-seed.err /tmp/ache-self.err
grep -qF "unexpected character '\\x1b'" /tmp/ache-seed.err || { echo "FAIL unexpected char not escaped"; exit 1; }
printf 'fn main() { print("\\\033") }\n' > /tmp/ache-ctrl4.ache
se=0; ./seed/ache lex /tmp/ache-ctrl4.ache > /dev/null 2> /tmp/ache-seed.err || se=$?
ee=0; /tmp/ache-lex /tmp/ache-ctrl4.ache > /dev/null 2> /tmp/ache-self.err || ee=$?
[ $se -eq 1 ] && [ $ee -eq 1 ] || { echo "FAIL ctrl bad escape exit ($se/$ee)"; exit 1; }
diff /tmp/ache-seed.err /tmp/ache-self.err
grep -qF "invalid escape sequence '\\\\x1b'" /tmp/ache-seed.err || grep -qF 'x1b' /tmp/ache-seed.err || { echo "FAIL invalid escape not escaped"; exit 1; }
# escaping must stay linear: a 200k literal (clean, and with one
# ESC near the end) lexes fast in the Ache tools too -- rebuilding
# the displayed text byte by byte used to copy the whole prefix
# every step and OOM on exactly this shape
awk 'BEGIN { printf "fn main() { print(\""; for (i = 0; i < 200000; i++) printf "a"; printf "\") }\n" }' > /tmp/ache-longlit.ache
./seed/ache lex /tmp/ache-longlit.ache > /tmp/ache-seed.tokens
$TO /tmp/ache-lex /tmp/ache-longlit.ache > /tmp/ache-self.tokens
diff /tmp/ache-seed.tokens /tmp/ache-self.tokens
awk 'BEGIN { printf "fn main() { print(\""; for (i = 0; i < 200000; i++) printf "a"; printf "\033b\") }\n" }' > /tmp/ache-longlit.ache
./seed/ache lex /tmp/ache-longlit.ache > /tmp/ache-seed.tokens
$TO /tmp/ache-lex /tmp/ache-longlit.ache > /tmp/ache-self.tokens
diff /tmp/ache-seed.tokens /tmp/ache-self.tokens
grep -qF '\x1bb' /tmp/ache-self.tokens || { echo "FAIL long literal ESC not escaped"; exit 1; }
# a NUL byte anywhere (comment, string, identifier) is a lex error,
# never silent truncation: read_file must fail like the seed lexer
for nulsrc in '// hi\0there\nfn main() {}\n' \
              'fn main() { print("a\0b") }\n' \
              'fn ma\0in() {}\n'; do
    printf "$nulsrc" > /tmp/ache-nul.ache
    se=0; ./seed/ache lex /tmp/ache-nul.ache > /tmp/ache-seed.out 2> /tmp/ache-seed.err || se=$?
    ee=0; /tmp/ache-lex /tmp/ache-nul.ache > /tmp/ache-self.out 2> /tmp/ache-self.err || ee=$?
    [ $se -eq 1 ] && [ $ee -eq 1 ] || { echo "FAIL NUL exit ($se/$ee)"; exit 1; }
    [ ! -s /tmp/ache-seed.out ] && [ ! -s /tmp/ache-self.out ] || { echo "FAIL NUL stdout not empty"; exit 1; }
    diff /tmp/ache-seed.err /tmp/ache-self.err
done
# read_file on a NUL-bearing data file names the file, not "source"
printf 'a\0b' > /tmp/ache-nuldata.bin
printf 'fn main() { print(read_file("/tmp/ache-nuldata.bin")) }\n' > /tmp/ache-nuldata.ache
./seed/ache emit-c /tmp/ache-nuldata.ache > /tmp/ache-nuldata.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-nuldata /tmp/ache-nuldata.c
err=$(/tmp/ache-nuldata 2>&1 >/dev/null) || true
[ "$err" = "error: NUL byte in /tmp/ache-nuldata.bin" ] || { echo "FAIL read_file NUL message: $err"; exit 1; }
printf 'fn main() { print("a\\tb\\rc") }\n' > /tmp/ache-escapes.ache
./seed/ache emit-c /tmp/ache-escapes.ache > /tmp/ache-escapes.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-escapes /tmp/ache-escapes.c
[ "$(/tmp/ache-escapes | od -An -c | tr -d ' \n')" = 'a\tb\rc\n' ] || { echo "FAIL tab/cr escapes"; exit 1; }
# check command: accepts runnable programs, rejects name errors
for f in examples/arrays.ache examples/enums.ache examples/fib.ache \
         examples/globals.ache examples/hello.ache examples/io.ache \
         examples/maps.ache \
         examples/match.ache examples/strings.ache examples/structs.ache \
         examples/types.ache \
         compiler/lex.ache compiler/parse.ache; do
    ./seed/ache check "$f" > /dev/null
done
printf 'fn main() { print(nope) }\n' > /tmp/ache-undef.ache
expect_fail 1 "undefined name accepted" ./seed/ache check /tmp/ache-undef.ache 2>/dev/null
printf 'fn main() { let x = 1\n x = 2 }\n' > /tmp/ache-immut.ache
expect_fail 1 "immutable assignment accepted" ./seed/ache check /tmp/ache-immut.ache 2>/dev/null
# checker written in Ache must match the seed check command exactly:
# stdout, stderr and exit code, on every source file and on bad programs
./seed/ache emit-c compiler/check.ache > /tmp/ache-check.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-check /tmp/ache-check.c
check_diff() {
    se=0; $TO ./seed/ache check "$1" > /tmp/ache-seed.out 2> /tmp/ache-seed.err || se=$?
    ee=0; $TO /tmp/ache-check "$1" > /tmp/ache-self.out 2> /tmp/ache-self.err || ee=$?
    if [ $se -ne $ee ]; then echo "FAIL check exit differs: $1"; exit 1; fi
    # Equal is not enough: both sides crashing, hanging or missing
    # identically must not pass. Fixtures exist, so 2 (usage/IO) is
    # a harness error here too; only 0 (accept) and 1 (reject) pass.
    [ $se -le 1 ] || { echo "FAIL check exit not clean: $1 (rc=$se)"; exit 1; }
    diff /tmp/ache-seed.out /tmp/ache-self.out
    diff /tmp/ache-seed.err /tmp/ache-self.err
}
for f in examples/*.ache examples/vision/hello.ache compiler/*.ache; do check_diff "$f"; done
# diverging bodies satisfy definite return: while-true with no
# escaping break, exit(...), and an if whose taken branch returns
printf 'fn f() -> int { while true { return 1 } } fn main() { print(f()) }\n' > /tmp/ache-div1.ache
printf 'fn f() -> int { exit(1) } fn main() { print(f()) }\n' > /tmp/ache-div2.ache
printf 'fn f() -> int { if true { return 1 } } fn main() { print(f()) }\n' > /tmp/ache-div3.ache
printf 'fn f() -> int { if false { print(1) } else { return 2 } } fn main() { print(f()) }\n' > /tmp/ache-div4.ache
printf 'fn f() -> int { while true { for i in 0..3 { break } return 1 } } fn main() { print(f()) }\n' > /tmp/ache-div5.ache
printf 'fn f() -> int { while true { break } } fn main() { print(f()) }\n' > /tmp/ache-div6.ache
printf 'fn f() -> int { if false { return 1 } } fn main() { print(f()) }\n' > /tmp/ache-div7.ache
for n in 1 2 3 4 5 6 7; do check_diff /tmp/ache-div$n.ache; done
for n in 1 2 3 4 5; do ./seed/ache check /tmp/ache-div$n.ache > /dev/null || { echo "FAIL diverging body $n rejected"; exit 1; }; done
expect_fail 1 "while-true break accepted as returning" ./seed/ache check /tmp/ache-div6.ache 2>/dev/null
expect_fail 1 "if-false return accepted as returning" ./seed/ache check /tmp/ache-div7.ache 2>/dev/null
# accepted diverging bodies must also emit -Werror-clean C: the
# exit builtin is noreturn, so an exit-only body is not a
# missing return in C either
for n in 1 2 3 4 5; do
    ./seed/ache emit-c /tmp/ache-div$n.ache > /tmp/ache-div$n.c
    cc -O2 -Wall -Wextra -Werror -o /tmp/ache-div$n /tmp/ache-div$n.c
done
[ "$(/tmp/ache-div3)" = "1" ] || { echo "FAIL diverging if-true value"; exit 1; }
[ "$(/tmp/ache-div4)" = "2" ] || { echo "FAIL diverging if-false value"; exit 1; }
expect_fail 1 "diverging exit body" /tmp/ache-div2
# the smallest int is spellable: magnitude 2^63 directly under a
# unary minus, decimal or hex, in expressions and match patterns;
# bare, overshot, or after a binary minus it stays out of range,
# and the two spellings duplicate as match arms
printf 'fn main() { print(-9223372036854775808) print(-0x8000000000000000) }\n' > /tmp/ache-minint1.ache
printf 'fn main() { print(9223372036854775808) }\n' > /tmp/ache-minint2.ache
printf 'fn main() { print(-9223372036854775809) }\n' > /tmp/ache-minint3.ache
printf 'fn main() { print(-0x8000000000000001) }\n' > /tmp/ache-minint4.ache
printf 'fn main() { print(0 - 9223372036854775808) }\n' > /tmp/ache-minint5.ache
printf 'fn main() { let x = -9223372036854775808 print(match x { -0x8000000000000000 => 7, _ => 8 }) }\n' > /tmp/ache-minint6.ache
printf 'fn main() { let x = 0 print(match x { -9223372036854775808 => 1, -0x8000000000000000 => 2, _ => 3 }) }\n' > /tmp/ache-minint7.ache
for n in 1 2 3 4 5 6 7; do check_diff /tmp/ache-minint$n.ache; done
./seed/ache check /tmp/ache-minint1.ache > /dev/null || { echo "FAIL smallest int rejected"; exit 1; }
./seed/ache check /tmp/ache-minint6.ache > /dev/null || { echo "FAIL smallest int pattern rejected"; exit 1; }
for n in 2 3 4 5 7; do expect_fail 1 "minint$n accepted" ./seed/ache check /tmp/ache-minint$n.ache 2>/dev/null; done
./seed/ache emit-c /tmp/ache-minint1.ache > /tmp/ache-minint.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-minint /tmp/ache-minint.c
[ "$(/tmp/ache-minint)" = "-9223372036854775808
-9223372036854775808" ] || { echo "FAIL smallest int value"; /tmp/ache-minint; exit 1; }
./seed/ache emit-c /tmp/ache-minint6.ache > /tmp/ache-minint6.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-minint6 /tmp/ache-minint6.c
[ "$(/tmp/ache-minint6)" = "7" ] || { echo "FAIL smallest int match"; exit 1; }
printf 'fn main() { print(nope) }\n' > /tmp/ache-neg1.ache
printf 'fn f(a: int) -> int { return a }\nfn main() { print(f("s")) }\n' > /tmp/ache-neg2.ache
printf 'fn main() { let xs = [1, "a"] }\n' > /tmp/ache-neg3.ache
printf 'fn main() { continue }\n' > /tmp/ache-neg4.ache
printf 'enum E { A, B(int) }\nfn main() { let e = E.C(1) }\n' > /tmp/ache-neg5.ache
printf 'fn f() { print(1) } fn main() { let x = f() print(x) }\n' > /tmp/ache-neg6.ache
printf 'fn f() -> string { return "s" } fn g(x: int) -> int { return x } fn main() { print(g(f())) }\n' > /tmp/ache-neg7.ache
printf 'fn f(a: int, a: int) -> int { return a } fn main() { print(f(1, 2)) }\n' > /tmp/ache-neg8.ache
printf 'fn main() { print(main()) }\n' > /tmp/ache-neg9.ache
printf 'fn f() { print(1) } fn main() { print(f()) }\n' > /tmp/ache-neg10.ache
printf 'enum E { A, B } fn main() { print(E.A) }\n' > /tmp/ache-neg11.ache
printf 'fn f() { print(1) } let x = f() fn main() { print(1) }\n' > /tmp/ache-neg12.ache
printf 'let x = 1 let x = 2 fn main() { print(x) }\n' > /tmp/ache-neg13.ache
printf 'let print = 1 fn main() { print(1) }\n' > /tmp/ache-neg14.ache
printf 'fn f() -> int { return 1 } let f = 2 fn main() { print(f) }\n' > /tmp/ache-neg15.ache
printf 'let x = nope fn main() { print(x) }\n' > /tmp/ache-neg16.ache
printf 'fn main() { if 1 { print(1) } }\n' > /tmp/ache-neg17.ache
printf 'fn main() { while "s" { break } }\n' > /tmp/ache-neg18.ache
printf 'fn main() { for x in 5 { print(x) } }\n' > /tmp/ache-neg19.ache
printf 'enum S { A } enum C { R } fn f() -> S { return C.R } fn main() { print(1) }\n' > /tmp/ache-neg20.ache
printf 'enum E { A(int), B } fn main() { let e = E.A("s") }\n' > /tmp/ache-neg21.ache
printf 'enum E { A(int), B } fn main() { let e = E.B() }\n' > /tmp/ache-neg22.ache
printf 'fn f() -> int { return 1 } fn main() { let f = 2 print(f()) }\n' > /tmp/ache-neg23.ache
printf 'fn main() { print(!1) }\n' > /tmp/ache-neg24.ache
printf 'fn main() { let x = 1 print(x.y) }\n' > /tmp/ache-neg25.ache
printf 'fn main() { let mut b = true b += true }\n' > /tmp/ache-neg26.ache
printf 'fn main() { eprint([1, 2]) }\n' > /tmp/ache-neg27.ache
printf 'enum S { A } enum C { R } struct P { s: S } fn main() { let p = P(C.R) }\n' > /tmp/ache-neg28.ache
printf 'fn main() { p.x = 1 }\n' > /tmp/ache-neg29.ache
printf 'fn f(a0: int, a1: int, a2: int, a3: int, a4: int, a5: int, a6: int, a7: int, a8: int, a9: int, a10: int, a11: int, a12: int, a13: int, a14: int, a15: int, a16: int, a17: int, a18: int, a19: int) -> int { return a19 } fn main() { print(f(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19)) }\n' > /tmp/ache-manyparams.ache
{ printf 'fn main() { print(1'; i=0; while [ $i -lt 600 ]; do printf '+1'; i=$((i+1)); done; printf ') }\n'; } > /tmp/ache-deep.ache
printf 'enum E { A(int), B } fn main() { let e = E.B print(match e { E.A(v) => v }) }\n' > /tmp/ache-neg30.ache
printf 'fn main() { print(match 1 { 1 => 10, _ => "s" }) }\n' > /tmp/ache-neg31.ache
printf 'fn main() { print(match 1 { _ => 1, 1 => 2 }) }\n' > /tmp/ache-neg32.ache
printf 'struct P { x: int } struct P { y: int } fn main() { print(1) }\n' > /tmp/ache-neg33.ache
printf 'struct P { x: int, x: string } fn main() { print(1) }\n' > /tmp/ache-neg34.ache
printf 'enum E { A, A } fn main() { print(1) }\n' > /tmp/ache-neg35.ache
printf 'fn f() -> int { let x = 1 } fn main() { print(f()) }\n' > /tmp/ache-neg36.ache
printf 'fn f(a) -> int { return a } fn main() { print(f(1)) }\n' > /tmp/ache-neg37.ache
printf 'fn main() -> string { return "s" }\n' > /tmp/ache-neg38.ache
printf 'struct P { x: int } enum E { A(P) } fn main() { print(1) }\n' > /tmp/ache-neg39.ache
printf 'struct P { x: int } fn P() -> int { return 1 } fn main() { print(1) }\n' > /tmp/ache-neg40.ache
printf 'fn main() { print(match [1] { _ => 1 }) }\n' > /tmp/ache-neg41.ache
printf 'fn main() { print(match 1 { }) }\n' > /tmp/ache-neg42.ache
printf 'enum E { A, B } fn main() { let e = E.A print(match e { E.A => 1, E.A => 2, _ => 0 }) }\n' > /tmp/ache-neg43.ache
printf 'fn main() { print(match 1 { x => x, _ => 0 }) }\n' > /tmp/ache-neg44.ache
printf 'fn main() { print(match 1 { "a" => 1, _ => 0 }) }\n' > /tmp/ache-neg45.ache
printf 'fn main() { print(match 1 { 1 => 1, 1 => 2, _ => 0 }) }\n' > /tmp/ache-neg46.ache
printf 'fn f() -> int { return b }\nlet a = f()\nlet b = 42\nfn main() { print(a) }\n' > /tmp/ache-neg47.ache
printf 'fn f(b: int) -> int { return b }\nlet a = f(7)\nlet b = 42\nfn main() { print(a) }\n' > /tmp/ache-neg48.ache
printf 'fn g() -> int { return b }\nfn f() -> int { return g() }\nlet a = f()\nlet b = 42\nfn main() { print(a) }\n' > /tmp/ache-neg49.ache
# nil has no type yet: every context must reject it, seed and Ache alike
printf 'fn f(s: string) -> string { return s } fn main() { print(len(f(nil))) }\n' > /tmp/ache-neg50.ache
printf 'fn main() { let x = nil print(x) }\n' > /tmp/ache-neg51.ache
printf 'let x = nil fn main() { print(x) }\n' > /tmp/ache-neg52.ache
printf 'fn main() { print(nil) }\n' > /tmp/ache-neg53.ache
printf 'fn main() { print(len(nil)) }\n' > /tmp/ache-neg54.ache
printf 'fn main() { let mut s = "a" s += nil print(s) }\n' > /tmp/ache-neg55.ache
printf 'fn main() { let xs = ["a", nil] print(xs[0]) }\n' > /tmp/ache-neg56.ache
printf 'fn f() -> string { return nil } fn main() { print(f()) }\n' > /tmp/ache-neg57.ache
# a range is only a for iterable; a struct cannot contain itself
printf 'fn main() { let x = 1..5 print(x) }\n' > /tmp/ache-neg58.ache
printf 'fn main() { for i in (1..3)..9 { print(i) } }\n' > /tmp/ache-neg59.ache
printf 'struct A { a: A } fn main() { print(1) }\n' > /tmp/ache-neg60.ache
printf 'struct A { b: B } struct B { a: A } fn main() { print(1) }\n' > /tmp/ache-neg61.ache
# a range nested inside the iterable (array literal, call argument)
# is not the iterable itself and must not consume the permission
printf 'fn main() { for i in [1..3] { print(i) } }\n' > /tmp/ache-neg62.ache
printf 'fn f(x: int) -> int { return x } fn main() { for i in [f(1..3)] { print(i) } }\n' > /tmp/ache-neg63.ache
for f in /tmp/ache-neg1.ache /tmp/ache-neg2.ache /tmp/ache-neg3.ache \
         /tmp/ache-neg4.ache /tmp/ache-neg5.ache /tmp/ache-neg6.ache \
         /tmp/ache-neg7.ache /tmp/ache-neg8.ache /tmp/ache-neg9.ache \
         /tmp/ache-neg10.ache /tmp/ache-neg11.ache /tmp/ache-neg12.ache \
         /tmp/ache-neg13.ache /tmp/ache-neg14.ache /tmp/ache-neg15.ache \
         /tmp/ache-neg16.ache /tmp/ache-neg17.ache /tmp/ache-neg18.ache \
         /tmp/ache-neg19.ache /tmp/ache-neg20.ache /tmp/ache-neg21.ache \
         /tmp/ache-neg22.ache /tmp/ache-neg23.ache /tmp/ache-neg24.ache \
         /tmp/ache-neg25.ache /tmp/ache-neg26.ache /tmp/ache-neg27.ache \
         /tmp/ache-neg28.ache /tmp/ache-neg29.ache \
         /tmp/ache-manyparams.ache /tmp/ache-deep.ache /tmp/ache-neg30.ache \
         /tmp/ache-neg31.ache /tmp/ache-neg32.ache /tmp/ache-neg33.ache \
         /tmp/ache-neg34.ache /tmp/ache-neg35.ache /tmp/ache-neg36.ache \
         /tmp/ache-neg37.ache /tmp/ache-neg38.ache /tmp/ache-neg39.ache \
         /tmp/ache-neg40.ache /tmp/ache-neg41.ache /tmp/ache-neg42.ache \
         /tmp/ache-neg43.ache /tmp/ache-neg44.ache /tmp/ache-neg45.ache \
         /tmp/ache-neg46.ache /tmp/ache-neg47.ache /tmp/ache-neg48.ache /tmp/ache-neg49.ache \
         /tmp/ache-neg50.ache /tmp/ache-neg51.ache /tmp/ache-neg52.ache \
         /tmp/ache-neg53.ache /tmp/ache-neg54.ache /tmp/ache-neg55.ache \
         /tmp/ache-neg56.ache /tmp/ache-neg57.ache /tmp/ache-neg58.ache /tmp/ache-neg59.ache \
         /tmp/ache-neg60.ache /tmp/ache-neg61.ache /tmp/ache-neg62.ache \
         /tmp/ache-neg63.ache; do check_diff "$f"; done
# review regressions: programs the checker must reject
reject() {
    printf '%s\n' "$2" > /tmp/ache-reject.ache
    # Exactly rc 1: a crash (139) or hang (124) is not a rejection.
    rc=0; $TO ./seed/ache check /tmp/ache-reject.ache 2>/dev/null || rc=$?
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
printf 'fn main() { let f = |x| x + 1 print(f(1)) }\n' > /tmp/ache-lambda.ache
check_diff /tmp/ache-lambda.ache
# a bad call target still checks its arguments first
printf 'fn main() { print((1)(nope)) }\n' > /tmp/ache-badcallee.ache
check_diff /tmp/ache-badcallee.ache
# a bare payload variant pattern would silently drop the payload;
# (_) is the explicit spelling, in seed and self-hosted checker alike
printf 'enum E { A(int), B } fn main() { let e = E.A(7) print(match e { E.A => 1, E.B => 2 }) }\n' > /tmp/ache-barepat.ache
check_diff /tmp/ache-barepat.ache
reject "bare payload pattern" 'enum E { A(int), B } fn main() { let e = E.A(7) print(match e { E.A => 1, E.B => 2 }) }'
# the diagnostic points at the offending arm, not the match, and
# names the (_) spelling
printf 'enum E { A(int), B }\nfn main() {\n    let e = E.A(7)\n    print(match e {\n        E.A => 1,\n        E.B => 2\n    })\n}\n' > /tmp/ache-barepat2.ache
err=$(./seed/ache check /tmp/ache-barepat2.ache 2>&1 >/dev/null) || true
case "$err" in
    "error 5:"*"(_) to ignore it: 'A'") ;;
    *) echo "FAIL bare payload diagnostic: $err"; exit 1 ;;
esac
check_diff /tmp/ache-barepat2.ache
printf 'enum E { A(int), B } fn main() { let e = E.A(7) print(match e { E.A(_) => 1, E.B => 2 }) }\n' > /tmp/ache-wildpat.ache
check_diff /tmp/ache-wildpat.ache
# bool match with both arms is exhaustive without a wildcard
printf 'fn main() { print(match true { true => "yes", false => "no" }) print(match false { false => "no", true => "yes" }) }\n' > /tmp/ache-boolmatch.ache
check_diff /tmp/ache-boolmatch.ache
./seed/ache emit-c /tmp/ache-boolmatch.ache > /tmp/ache-boolmatch.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-boolmatch /tmp/ache-boolmatch.c
[ "$(/tmp/ache-boolmatch)" = "yes
no" ] || { echo "FAIL bool match exhaustive"; exit 1; }
# a bare expression statement discards its value explicitly, so it
# compiles under -Werror; it is still evaluated (assignment lands,
# and a trapping expression still traps)
printf 'struct P { x: int }\nfn main() { [1, 2] let mut x = 1 1 x P(1) "s" 1.5 true match 1 { 1 => 10, _ => 20 } x = 2 print(x) }\n' > /tmp/ache-exprstmt.ache
./seed/ache emit-c /tmp/ache-exprstmt.ache > /tmp/ache-exprstmt.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-exprstmt /tmp/ache-exprstmt.c
[ "$(/tmp/ache-exprstmt)" = "2" ] || { echo "FAIL expression statement"; exit 1; }
check_diff /tmp/ache-exprstmt.ache
printf 'fn main() { 1 / 0 print(1) }\n' > /tmp/ache-exprtrap.ache
./seed/ache emit-c /tmp/ache-exprtrap.ache > /tmp/ache-exprtrap.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-exprtrap /tmp/ache-exprtrap.c
expect_fail 1 "expression statement trap ran" /tmp/ache-exprtrap > /tmp/ache-exprtrap.out 2> /tmp/ache-exprtrap.err
grep -q "division by zero" /tmp/ache-exprtrap.err || { echo "FAIL expression statement trap message"; exit 1; }
# shadowing initializer reads the outer binding
printf 'fn main() { let x = 10 if true { let x = x + 1 print(x) } }\n' > /tmp/ache-shadow.ache
./seed/ache emit-c /tmp/ache-shadow.ache > /tmp/ache-shadow.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-shadow /tmp/ache-shadow.c
[ "$(/tmp/ache-shadow)" = "11" ] || { echo "FAIL shadow initializer"; exit 1; }
# a shadowing declaration must not collide with a literal x_1 name
printf 'enum E { A(int), B }\nlet mut x = 100\nlet mut x_1 = 200\nfn main() { print(match E.A(7) { E.A(x) => x + x_1, E.B => 0 }) }\n' > /tmp/ache-shadowcoll1.ache
./seed/ache emit-c /tmp/ache-shadowcoll1.ache > /tmp/ache-shadowcoll1.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-shadowcoll1 /tmp/ache-shadowcoll1.c
[ "$(/tmp/ache-shadowcoll1)" = "207" ] || { echo "FAIL shadow collision match binder"; exit 1; }
printf 'fn main() { let x_1 = 10 let x = 1 if true { let x = 2 print(x + x_1) } }\n' > /tmp/ache-shadowcoll2.ache
./seed/ache emit-c /tmp/ache-shadowcoll2.ache > /tmp/ache-shadowcoll2.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-shadowcoll2 /tmp/ache-shadowcoll2.c
[ "$(/tmp/ache-shadowcoll2)" = "12" ] || { echo "FAIL shadow collision local"; exit 1; }
printf 'fn main() { let x = 1 if true { let x = 2 let x_1 = 10 print(x + x_1) } }\n' > /tmp/ache-shadowcoll3.ache
./seed/ache emit-c /tmp/ache-shadowcoll3.ache > /tmp/ache-shadowcoll3.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-shadowcoll3 /tmp/ache-shadowcoll3.c
[ "$(/tmp/ache-shadowcoll3)" = "12" ] || { echo "FAIL shadow collision reverse order"; exit 1; }
# emit-c failure leaves stdout empty
printf 'struct Node { next: Node }\nfn main() { print(1) }\n' > /tmp/ache-cyclic.ache
expect_fail 1 "cyclic struct accepted" ./seed/ache emit-c /tmp/ache-cyclic.ache > /tmp/ache-cyclic.out 2>/dev/null
[ ! -s /tmp/ache-cyclic.out ] || { echo "FAIL emit-c wrote partial output"; exit 1; }
# runtime traps: missing map key and out-of-range chr compile clean and trap
printf 'fn main() { let mut m = map_new() print(map_get(m, "nope")) }\n' > /tmp/ache-mapmiss.ache
./seed/ache emit-c /tmp/ache-mapmiss.ache > /tmp/ache-mapmiss.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-mapmiss /tmp/ache-mapmiss.c
expect_fail 1 "map_get missing key" /tmp/ache-mapmiss 2>/dev/null
# chr(0) traps too: strings cannot hold NUL, so it must not silently
# become the empty string (same rule as read_file/read_line above).
for bad_chr in 0 256 -1; do
    printf 'fn main() { print(len(chr(%s))) }\n' "$bad_chr" > /tmp/ache-chr.ache
    ./seed/ache emit-c /tmp/ache-chr.ache > /tmp/ache-chr.c
    cc -O2 -Wall -Wextra -Werror -o /tmp/ache-chr /tmp/ache-chr.c
    rc=0; err=$(/tmp/ache-chr 2>&1 >/dev/null) || rc=$?
    [ $rc -eq 1 ] && [ "$err" = "chr out of range" ] || { echo "FAIL chr($bad_chr) rc=$rc err=$err"; exit 1; }
done
printf 'fn main() { print(len(chr(1))) print(len(chr(255))) }\n' > /tmp/ache-chr.ache
./seed/ache emit-c /tmp/ache-chr.ache > /tmp/ache-chr.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-chr /tmp/ache-chr.c
[ "$(/tmp/ache-chr)" = "1
1" ] || { echo "FAIL chr bounds"; exit 1; }
# deep non-tail recursion traps with a diagnostic instead of SIGSEGV;
# moderate recursion still runs (the guard is not a depth limit)
printf 'fn f(n: int) -> int { if n == 0 { return 0 } return f(n - 1) + len(str(n)) }\nfn main() { print(f(500000)) }\n' > /tmp/ache-deep.ache
./seed/ache emit-c /tmp/ache-deep.ache > /tmp/ache-deep.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-deep /tmp/ache-deep.c
rc=0; err=$($TO /tmp/ache-deep 2>&1 >/dev/null) || rc=$?
[ $rc -eq 1 ] && [ "$err" = "stack overflow" ] || { echo "FAIL deep recursion rc=$rc err=$err"; exit 1; }
printf 'fn f(n: int) -> int { if n == 0 { return 0 } return f(n - 1) + 1 }\nfn main() { print(f(10000)) }\n' > /tmp/ache-deep.ache
./seed/ache emit-c /tmp/ache-deep.ache > /tmp/ache-deep.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-deep /tmp/ache-deep.c
[ "$(/tmp/ache-deep)" = "10000" ] || { echo "FAIL moderate recursion"; exit 1; }
# out of memory is its own diagnostic: every prelude allocation is
# checked, so a failed malloc/realloc/calloc exits 1 with "out of
# memory" instead of segfaulting into the stack-overflow handler.
# ulimit -v is only enforced on Linux; elsewhere skip the run (the
# routing greps still pin all three wrappers into the prelude).
printf 'fn main() { let mut s = "x" let mut i = 0 while i < 40 { s = s + s i = i + 1 } print(len(s)) }\n' > /tmp/ache-oom.ache
./seed/ache emit-c /tmp/ache-oom.ache > /tmp/ache-oom.c
grep -qx '#define malloc ache_xmalloc' /tmp/ache-oom.c || { echo "FAIL malloc not routed to checked wrapper"; exit 1; }
grep -qx '#define calloc ache_xcalloc' /tmp/ache-oom.c || { echo "FAIL calloc not routed to checked wrapper"; exit 1; }
grep -qx '#define realloc ache_xrealloc' /tmp/ache-oom.c || { echo "FAIL realloc not routed to checked wrapper"; exit 1; }
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-oom /tmp/ache-oom.c
if [ "$(uname -s)" = "Linux" ]; then
    rc=0; err=$( (ulimit -v 65536; exec $TO /tmp/ache-oom) 2>&1 >/dev/null ) || rc=$?
    [ $rc -eq 1 ] && [ "$err" = "out of memory" ] || { echo "FAIL oom rc=$rc err=$err"; exit 1; }
    # the seed compiler itself is under the same rule: checking a
    # huge file under a tight address-space limit exits 1 with a
    # diagnostic, never a bare segfault
    awk 'BEGIN{print "fn main() {"; for(i=0;i<500000;i++) print "print(1)"; print "}"}' > /tmp/ache-big.ache
    rc=0; err=$( (ulimit -v 32768; exec $TO ./seed/ache check /tmp/ache-big.ache) 2>&1 >/dev/null ) || rc=$?
    [ $rc -eq 1 ] && [ "$err" = "error: out of memory" ] || { echo "FAIL seed oom rc=$rc err=$err"; exit 1; }
fi
# strcat/join/path_join size arithmetic is checked: la+lb+1 (and
# join's running total) must trap "result too large" instead of
# wrapping to a small malloc that the following memcpy overruns.
# No Ache program can reach the wrap -- strcat/path_join operands
# are resident, repeat caps at SIZE_MAX/2, and join aliasing
# (N pointers to one L-byte string) tops out near M^2/32 bytes of
# claimed total for M bytes of memory -- so drive the emitted
# prelude directly with a fake strlen reporting huge lengths for
# sentinel pointers. The values sit at SIZE_MAX on purpose: a
# check that subtracts the huge operand from SIZE_MAX wraps
# itself and misses exactly these cases.
printf 'fn main() { print(1) }\n' > /tmp/ache-ovf.ache
./seed/ache emit-c /tmp/ache-ovf.ache > /tmp/ache-ovf.c
cat > /tmp/ache-ovf-head.c <<'EOF'
#include <stdio.h>
#include <stdint.h>
#include <stdbool.h>
#include <stdarg.h>
#include <string.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <time.h>
#include <errno.h>
#include <signal.h>
#include <unistd.h>
#include <dirent.h>
static const char *ovf_s1, *ovf_s2;
static size_t ovf_n1, ovf_n2;
static size_t ovf_fake_strlen(const char* s) {
  if (s == ovf_s1) return ovf_n1;
  if (s == ovf_s2) return ovf_n2;
  size_t n = 0; while (s[n]) n++; return n;
}
#define strlen ovf_fake_strlen
EOF
cat > /tmp/ache-ovf-tail.c <<'EOF'
#undef strlen
int main(int argc, char** argv) {
  /* referenced, not installed: a pre-fix segfault must stay a
     crash (139), not become the guard's rc-1 diagnostic */
  (void)argc; (void)ache_install_stack_guard;
  switch (argv[1][0]) {
  case 'c':  /* strcat left huge: (SIZE_MAX-4)+8+1 wraps to 4 */
    ovf_s1 = "a"; ovf_n1 = SIZE_MAX - 4;
    ovf_s2 = "b"; ovf_n2 = 8;
    printf("no trap %zu\n", strlen(ache_strcat(ovf_s1, ovf_s2))); break;
  case 'C':  /* strcat right = SIZE_MAX */
    ovf_s1 = "a"; ovf_n1 = 8;
    ovf_s2 = "b"; ovf_n2 = SIZE_MAX;
    printf("no trap %zu\n", strlen(ache_strcat(ovf_s1, ovf_s2))); break;
  case 'j': {  /* join aliased huge elements */
    ovf_s1 = "x"; ovf_n1 = SIZE_MAX / 2 + 2;
    int64_t data[2] = { (int64_t)(uintptr_t)ovf_s1, (int64_t)(uintptr_t)ovf_s1 };
    AcheArray a = { data, 2, 2 };
    printf("no trap %zu\n", strlen(ache_join(&a, "-"))); break; }
  case 'J': {  /* join huge separator: wrapped total is 1 */
    ovf_s1 = "-"; ovf_n1 = SIZE_MAX / 2;
    int64_t data[2] = { (int64_t)(uintptr_t)"x", (int64_t)(uintptr_t)"y" };
    AcheArray a = { data, 2, 2 };
    printf("no trap %zu\n", strlen(ache_join(&a, ovf_s1))); break; }
  case 'p':  /* path_join right huge; left stays real because
                the trim loop dereferences a[an-1] */
    ovf_s2 = "b"; ovf_n2 = SIZE_MAX - 1;
    printf("no trap %zu\n", strlen(ache_path_join("a", ovf_s2))); break;
  default:   /* real lengths still work through the fake strlen */
    printf("%s|%s\n", ache_strcat("ab", "cd"), ache_path_join("a", "b"));
  }
  return 0;
}
EOF
{ cat /tmp/ache-ovf-head.c
  grep -v '^#include' /tmp/ache-ovf.c | sed '/^int main(int argc/,$d'
  cat /tmp/ache-ovf-tail.c
} > /tmp/ache-ovf-harness.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-ovf-harness /tmp/ache-ovf-harness.c
[ "$(/tmp/ache-ovf-harness n)" = "abcd|a/b" ] || { echo "FAIL ovf harness sanity"; exit 1; }
for mode in c C j J p; do
    case $mode in
      c|C) want="strcat: result too large" ;;
      j|J) want="join: result too large" ;;
      p) want="path_join: result too large" ;;
    esac
    rc=0; $TO /tmp/ache-ovf-harness $mode > /tmp/ache-ovf.out 2> /tmp/ache-ovf.err || rc=$?
    [ $rc -eq 1 ] && [ ! -s /tmp/ache-ovf.out ] && grep -qx "$want" /tmp/ache-ovf.err || { echo "FAIL ovf mode $mode rc=$rc err=$(cat /tmp/ache-ovf.err)"; exit 1; }
done
# read_file loops instead of fseek/ftell: pipes and /proc work,
# a directory is an error, not an empty string
printf 'fn main() { print(read_file("/dev/stdin")) }\n' > /tmp/ache-rfpipe.ache
./seed/ache emit-c /tmp/ache-rfpipe.ache > /tmp/ache-rfpipe.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-rfpipe /tmp/ache-rfpipe.c
[ "$(printf hello | /tmp/ache-rfpipe)" = "hello" ] || { echo "FAIL read_file pipe"; exit 1; }
[ "$(head -c 200000 /dev/zero | tr '\0' x | /tmp/ache-rfpipe | wc -c)" = "200001" ] || { echo "FAIL read_file big pipe"; exit 1; }
printf 'fn main() { print(len(read_file("/proc/version")) > 0) }\n' > /tmp/ache-rfproc.ache
./seed/ache emit-c /tmp/ache-rfproc.ache > /tmp/ache-rfproc.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-rfproc /tmp/ache-rfproc.c
[ "$(/tmp/ache-rfproc)" = "1" ] || { echo "FAIL read_file /proc"; exit 1; }
printf 'fn main() { print(len(read_file("/tmp"))) }\n' > /tmp/ache-rfdir.ache
./seed/ache emit-c /tmp/ache-rfdir.ache > /tmp/ache-rfdir.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-rfdir /tmp/ache-rfdir.c
expect_fail 2 "read_file directory" /tmp/ache-rfdir 2>/dev/null
# IO failures exit 2 everywhere: a generated program trapping in
# read_file/list_dir/read_line/read_stdin, the seed CLI, and the
# self-hosted tools (which read their input through read_file)
# must agree, or scripts cannot tell a missing file from a
# source error. NUL input stays 1: that is bad content, not IO.
printf 'fn main() { print(read_file("/tmp/ache-no-such-file-xyz")) }\n' > /tmp/ache-rfmiss.ache
./seed/ache emit-c /tmp/ache-rfmiss.ache > /tmp/ache-rfmiss.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-rfmiss /tmp/ache-rfmiss.c
expect_fail 2 "read_file missing" /tmp/ache-rfmiss 2>/dev/null
expect_fail 2 "seed lex missing" ./seed/ache lex /tmp/ache-no-such-file-xyz 2>/dev/null
expect_fail 2 "self-hosted lex missing" /tmp/ache-lex /tmp/ache-no-such-file-xyz 2>/dev/null
printf 'fn main() { print(1) }\n' | ./seed/ache check /dev/stdin > /dev/null || { echo "FAIL seed check pipe"; exit 1; }
expect_fail 2 "seed check directory" ./seed/ache check /tmp 2>/dev/null
# leading-zero literals are decimal, unused params compile, print is void
printf 'fn f(a: int) -> int { return 010 } fn main() { print(f(2)) }\n' > /tmp/ache-octal.ache
./seed/ache emit-c /tmp/ache-octal.ache > /tmp/ache-octal.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-octal /tmp/ache-octal.c
[ "$(/tmp/ache-octal)" = "10" ] || { echo "FAIL leading zero literal"; exit 1; }
printf 'fn main() { let x = print(1) print(x) }\n' > /tmp/ache-printvoid.ache
expect_fail 1 "print bound as value" ./seed/ache check /tmp/ache-printvoid.ache 2>/dev/null
# returning a void call is a statement; bare/void return in main exits 0
printf 'fn f() { return print(1) } fn main() { f() return print(2) }\n' > /tmp/ache-retvoid.ache
./seed/ache emit-c /tmp/ache-retvoid.ache > /tmp/ache-retvoid.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-retvoid /tmp/ache-retvoid.c
[ "$(/tmp/ache-retvoid)" = "1
2" ] || { echo "FAIL return void call"; exit 1; }
printf 'fn main() { print(1) return }\n' > /tmp/ache-retbare.ache
./seed/ache emit-c /tmp/ache-retbare.ache > /tmp/ache-retbare.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-retbare /tmp/ache-retbare.c
/tmp/ache-retbare > /dev/null || { echo "FAIL bare return in main"; exit 1; }
# field type comes from the owner struct, not the first same-named field;
# a local may shadow an enum name
printf 'struct Other { v: int } struct Inner { v: string } struct Outer { inner: Inner } fn f() -> Inner { return Inner("s") } fn main() { let o = Outer(Inner("t")) print(o.inner.v) print(f().v) }\n' > /tmp/ache-fieldowner.ache
./seed/ache emit-c /tmp/ache-fieldowner.ache > /tmp/ache-fieldowner.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-fieldowner /tmp/ache-fieldowner.c
[ "$(/tmp/ache-fieldowner)" = "t
s" ] || { echo "FAIL field owner type"; exit 1; }
printf 'struct Q { x: int } struct P { x: string } fn f() -> P { return P("s") } fn g(v: int) -> int { return v } fn main() { print(g(f().x)) }\n' > /tmp/ache-fieldowner-neg.ache
check_diff /tmp/ache-fieldowner-neg.ache
printf 'struct P { x: int } enum E { A, B } fn main() { let E = P(7) print(E.x) }\n' > /tmp/ache-enumshadow.ache
./seed/ache emit-c /tmp/ache-enumshadow.ache > /tmp/ache-enumshadow.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-enumshadow /tmp/ache-enumshadow.c
[ "$(/tmp/ache-enumshadow)" = "7" ] || { echo "FAIL enum name shadowed by local"; exit 1; }
# a variable may share its type's name; generated C must still compile
printf 'enum E { A, B } fn f(E: E) -> int { return match E { E.A => 1, E.B => 2 } } fn main() { let E = E.B print(f(E)) print(match E { E.A => 10, E.B => 20 }) }\n' > /tmp/ache-typename.ache
./seed/ache emit-c /tmp/ache-typename.ache > /tmp/ache-typename.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-typename /tmp/ache-typename.c
[ "$(/tmp/ache-typename)" = "2
20" ] || { echo "FAIL variable named as its type"; exit 1; }
printf 'enum E { A, B } fn main() { for E in 0..match E.B { E.A => 1, E.B => 2 } { print(E) } }\n' > /tmp/ache-forshadow.ache
./seed/ache emit-c /tmp/ache-forshadow.ache > /tmp/ache-forshadow.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-forshadow /tmp/ache-forshadow.c
[ "$(/tmp/ache-forshadow)" = "0
1" ] || { echo "FAIL loop variable shadows enum in bound"; exit 1; }
# emitter written in Ache: output must match the seed emit-c byte for
# byte (stdout, stderr and exit code) on every fixture below
./seed/ache emit-c compiler/emit.ache > /tmp/ache-emit.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-emit /tmp/ache-emit.c
emit_diff() {
    se=0; $TO ./seed/ache emit-c "$1" > /tmp/ache-seed.c 2> /tmp/ache-seed.err || se=$?
    ee=0; $TO /tmp/ache-emit "$1" > /tmp/ache-self.c 2> /tmp/ache-self.err || ee=$?
    if [ $se -ne $ee ]; then echo "FAIL emit exit differs: $1"; exit 1; fi
    # Equal is not enough: both sides crashing, hanging or missing
    # identically must not pass. Fixtures exist, so 2 (usage/IO) is
    # a harness error here too; only 0 (accept) and 1 (reject) pass.
    [ $se -le 1 ] || { echo "FAIL emit exit not clean: $1 (rc=$se)"; exit 1; }
    diff /tmp/ache-seed.c /tmp/ache-self.c
    diff /tmp/ache-seed.err /tmp/ache-self.err
}
printf 'fn add(a: int, b: int) -> int { return a + b }\nfn greet(name: string) -> string { return "hi " + name }\nfn ratio(x: float) -> float { return x / 2.0 }\nfn neg(b: bool) -> bool { return !b }\nfn main() { print(add(1_000, 010)) print(greet("ache")) print(ratio(3.0)) print(neg(true)) print("a" == "a") print("a" != "b") print(7 %% 3) print(1 << 4) print(256 >> 2) print(-5) print(len("hello")) eprint(true) eprint(1.5) print(str(42) + chr(33)) }\n' > /tmp/ache-emit1.ache
emit_diff /tmp/ache-emit1.ache
printf 'fn f() { return print(1) } fn main() { f() return print(2) }\n' > /tmp/ache-emit2.ache
emit_diff /tmp/ache-emit2.ache
for f in examples/*.ache examples/vision/hello.ache compiler/*.ache; do emit_diff "$f"; done
emit_diff /tmp/ache-cyclic.ache
emit_diff /tmp/ache-neg50.ache
emit_diff /tmp/ache-shadowcoll1.ache
emit_diff /tmp/ache-shadowcoll2.ache
emit_diff /tmp/ache-shadowcoll3.ache
printf 'fn main() { let mut xs = [1] match 1 { 1 => push(xs, 42), _ => push(xs, 0) } print(xs[0]) }\n' > /tmp/ache-voidarm.ache
check_diff /tmp/ache-voidarm.ache
emit_diff /tmp/ache-voidarm.ache
emit_diff /tmp/ache-boolmatch.ache
emit_diff /tmp/ache-badcallee.ache
emit_diff /tmp/ache-lambda.ache
emit_diff /tmp/ache-exprstmt.ache
emit_diff /tmp/ache-exprtrap.ache
check_diff /tmp/ache-badesc.ache
emit_diff /tmp/ache-badesc.ache
emit_diff /tmp/ache-escapes.ache
# the checker and emitter mirrors scan CR line endings the same way
for f in crcomment cronly crlf crdiag crstring; do
    check_diff /tmp/ache-$f.ache
    emit_diff /tmp/ache-$f.ache
done
# stage 2: the Ache-written emitter, compiled from its own output,
# emits byte-identical C for itself again
/tmp/ache-emit compiler/emit.ache > /tmp/ache-stage2.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-emit2 /tmp/ache-stage2.c
/tmp/ache-emit2 compiler/emit.ache > /tmp/ache-stage3.c
diff /tmp/ache-stage2.c /tmp/ache-stage3.c
# a long call chain from a global initializer is not deep nesting
{ i=0; while [ $i -lt 199 ]; do echo "fn f$i() -> int { return f$((i+1))() }"; i=$((i+1)); done
  echo 'fn f199() -> int { return 42 }'; echo 'let a = f0()'; echo 'fn main() { print(a) }'; } > /tmp/ache-chain.ache
check_diff /tmp/ache-chain.ache
emit_diff /tmp/ache-chain.ache
# the initializer walk stacks scopes per call frame: a callee's locals
# must not overwrite the caller's, or a parameter shadowing a later
# global is forgotten (false error) and a callee local named like a
# later global hides a real use-before-initialization (missed error)
printf 'fn f() -> int { let q = 2 return q }\nfn g(later: int) -> int { let t = f() return later + t }\nlet a = g(5)\nlet later = 10\nfn main() { print(a) }\n' > /tmp/ache-initframe1.ache
./seed/ache check /tmp/ache-initframe1.ache > /dev/null || { echo "FAIL init frame shadow"; exit 1; }
check_diff /tmp/ache-initframe1.ache
emit_diff /tmp/ache-initframe1.ache
printf 'fn f() -> int { let later = 2 return later }\nfn g(p: int) -> int { let t = f() return later + t + p }\nlet a = g(1)\nlet later = 10\nfn main() { print(a) }\n' > /tmp/ache-initframe2.ache
expect_fail 1 "init frame hides uninitialized global" ./seed/ache check /tmp/ache-initframe2.ache 2>/dev/null
check_diff /tmp/ache-initframe2.ache
emit_diff /tmp/ache-initframe2.ache
# a lambda reachable from a global initializer is rejected as
# unsupported, not misreported by the initializer walk: its
# parameter shadowing a later global is a binder, not a use
# before initialization
printf 'fn g() -> int { let f = |later| later + 1 return f(5) }\nlet a = g()\nlet later = 10\nfn main() { print(a) }\n' > /tmp/ache-initlambda.ache
rc=0; ./seed/ache check /tmp/ache-initlambda.ache 2> /tmp/ache-initlambda.err || rc=$?
[ $rc -eq 1 ] && grep -q "lambda not supported yet" /tmp/ache-initlambda.err || { echo "FAIL init lambda diagnostic rc=$rc"; cat /tmp/ache-initlambda.err; exit 1; }
check_diff /tmp/ache-initlambda.ache
emit_diff /tmp/ache-initlambda.ache
# pack must not write a module the reader calls corrupt: a left-deep
# chain in the window past the reader's AST depth limit (but under
# the checker's) is refused, and an existing output is left alone
{ printf 'fn main() { print(1'; i=1; while [ $i -lt 510 ]; do printf '+1'; i=$((i+1)); done; printf ') }\n'; } > /tmp/ache-packdeep.ache
printf 'sentinel\n' > /tmp/ache-packdeep.acheb
expect_fail 1 "pack wrote a too-deep module" ./seed/ache pack /tmp/ache-packdeep.ache /tmp/ache-packdeep.acheb 2>/dev/null
[ "$(cat /tmp/ache-packdeep.acheb)" = "sentinel" ] || { echo "FAIL pack clobbered output on refusal"; exit 1; }
# typedefs emit in dependency order, in the repeated-scan order: a
# type whose dependency is declared after it waits a round, so B and
# C (independent) precede A even though A is declared first. A long
# reverse dependency chain must stay near-linear, not cubic.
printf 'struct A { x: C }\nstruct B { x: int }\nstruct C { x: int }\nfn main() { print(1) }\n' > /tmp/ache-typedef-order.ache
emit_diff /tmp/ache-typedef-order.ache
{ i=0; while [ $i -lt 399 ]; do echo "struct S$i { x: S$((i+1)) }"; i=$((i+1)); done
  echo 'struct S399 { x: int }'; echo 'fn main() { print(1) }'; } > /tmp/ache-revtypes.ache
emit_diff /tmp/ache-revtypes.ache
printf 'struct A { x: B }\nstruct B { x: A }\nfn main() { print(1) }\n' > /tmp/ache-cyclic2.ache
emit_diff /tmp/ache-cyclic2.ache
# range bounds evaluate left to right: the lower bound is read before
# the upper bound's side effects run
printf 'let mut x = 0\nfn hi() -> int { x = 5 return 3 }\nfn main() { for i in x..hi() { print(i) } print(x) }\n' > /tmp/ache-rangeorder.ache
./seed/ache emit-c /tmp/ache-rangeorder.ache > /tmp/ache-rangeorder.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-rangeorder /tmp/ache-rangeorder.c
[ "$(/tmp/ache-rangeorder)" = "0
1
2
5" ] || { echo "FAIL range bound order"; exit 1; }
emit_diff /tmp/ache-rangeorder.ache
# push/map_set mutate through their first argument: a temporary target
# would silently discard the mutation, so it is an error
printf 'fn main() { push([1, 2], 3) }\n' > /tmp/ache-pushtemp.ache
expect_fail 1 "push to temporary accepted" ./seed/ache check /tmp/ache-pushtemp.ache 2>/dev/null
check_diff /tmp/ache-pushtemp.ache
emit_diff /tmp/ache-pushtemp.ache
printf 'fn main() { push(split("a,b", ","), "c") }\n' > /tmp/ache-pushsplit.ache
expect_fail 1 "push to call result accepted" ./seed/ache check /tmp/ache-pushsplit.ache 2>/dev/null
check_diff /tmp/ache-pushsplit.ache
emit_diff /tmp/ache-pushsplit.ache
printf 'fn main() { map_set(map_new(), "k", 1) }\n' > /tmp/ache-mapsettemp.ache
expect_fail 1 "map_set on temporary accepted" ./seed/ache check /tmp/ache-mapsettemp.ache 2>/dev/null
check_diff /tmp/ache-mapsettemp.ache
emit_diff /tmp/ache-mapsettemp.ache
# ? and ?. parse (so the tokens keep their meaning reserved) but
# Option/Result are not in yet: check rejects them with a directed
# message instead of passing and dying in codegen
printf 'fn f() -> int { return 1 }\nfn main() { print(f()?) }\n' > /tmp/ache-tryop.ache
expect_fail 1 "? accepted by check" ./seed/ache check /tmp/ache-tryop.ache 2>/dev/null
check_diff /tmp/ache-tryop.ache
emit_diff /tmp/ache-tryop.ache
printf 'struct P { x: int }\nfn main() { let p = P(1) print(p?.x) }\n' > /tmp/ache-optchain.ache
./seed/ache parse /tmp/ache-optchain.ache > /tmp/ache-seed.ast
/tmp/ache-parse /tmp/ache-optchain.ache > /tmp/ache-self.ast
diff /tmp/ache-seed.ast /tmp/ache-self.ast
grep -qF '(try ?.' /tmp/ache-seed.ast || { echo "FAIL ?. not kept on try node"; exit 1; }
expect_fail 1 "?. accepted by check" ./seed/ache check /tmp/ache-optchain.ache 2>/dev/null
check_diff /tmp/ache-optchain.ache
emit_diff /tmp/ache-optchain.ache
# compound assignment evaluates its target exactly once, before the
# right side: the index function runs once and the element it named
# is the element updated
printf 'let mut n = 0\nfn idx() -> int { n = n + 1 return n }\nfn main() { let mut xs = [10, 20, 30] xs[idx()] += 100 print(xs[0]) print(xs[1]) print(xs[2]) print(n) }\n' > /tmp/ache-cmpidx.ache
./seed/ache emit-c /tmp/ache-cmpidx.ache > /tmp/ache-cmpidx.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-cmpidx /tmp/ache-cmpidx.c
[ "$(/tmp/ache-cmpidx)" = "10
120
30
1" ] || { echo "FAIL compound index assignment"; exit 1; }
emit_diff /tmp/ache-cmpidx.ache
# the target is read before the right side runs, for fields too
printf 'struct G { s: int, f: float, t: string }\nlet mut g = G(10, 1.5, "a")\nfn bump() -> int { g.s = 99 return 1 }\nfn main() { g.s += bump() print(g.s) g.f += 2.5 print(g.f) g.t += "b" print(g.t) let mut ss = ["x", "y"] ss[1] += "z" print(ss[1]) }\n' > /tmp/ache-cmpfield.ache
./seed/ache emit-c /tmp/ache-cmpfield.ache > /tmp/ache-cmpfield.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-cmpfield /tmp/ache-cmpfield.c
[ "$(/tmp/ache-cmpfield)" = "11
4
ab
yz" ] || { echo "FAIL compound field assignment"; exit 1; }
emit_diff /tmp/ache-cmpfield.ache
# an indexed compound target is also read before the right side runs,
# even when the right side rewrites that same element
printf 'let mut xs = [10, 20]\nlet mut ss = ["a", "b"]\nfn bump() -> int { xs[0] = 99 return 1 }\nfn bumps() -> string { ss[0] = "z" return "b" }\nfn main() { xs[0] += bump() print(xs[0]) ss[0] += bumps() print(ss[0]) }\n' > /tmp/ache-cmpread.ache
./seed/ache emit-c /tmp/ache-cmpread.ache > /tmp/ache-cmpread.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-cmpread /tmp/ache-cmpread.c
[ "$(/tmp/ache-cmpread)" = "11
ab" ] || { echo "FAIL compound index read order"; exit 1; }
emit_diff /tmp/ache-cmpread.ache
# %= completes the arithmetic compound assignments: int-only like
# binary %, same ache_mod trap, target read before the right side
printf 'struct G { s: int }\nlet mut g = G(29)\nlet mut n = 0\nfn idx() -> int { n = n + 1 return n }\nfn main() { let mut x = 17 x %%= 5 print(x) print(x %%= 1) let mut y = 0 - 17 y %%= 5 print(y) g.s %%= 7 print(g.s) let mut xs = [10, 23, 30] xs[idx()] %%= 6 print(xs[0]) print(xs[1]) print(xs[2]) print(n) let mut m = 0 - 9223372036854775807 - 1 m %%= 0 - 1 print(m) }\n' > /tmp/ache-cmpmod.ache
./seed/ache emit-c /tmp/ache-cmpmod.ache > /tmp/ache-cmpmod.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-cmpmod /tmp/ache-cmpmod.c
[ "$(/tmp/ache-cmpmod)" = "2
0
-2
1
10
5
30
1
0" ] || { echo "FAIL compound modulo assignment"; exit 1; }
check_diff /tmp/ache-cmpmod.ache
emit_diff /tmp/ache-cmpmod.ache
printf 'fn main() { let mut x = 5 x %%= 0 print(x) }\n' > /tmp/ache-cmpmod0.ache
./seed/ache emit-c /tmp/ache-cmpmod0.ache > /tmp/ache-cmpmod0.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-cmpmod0 /tmp/ache-cmpmod0.c
rc=0; /tmp/ache-cmpmod0 > /tmp/ache-cmpmod0.out 2> /tmp/ache-cmpmod0.err || rc=$?
[ $rc -eq 1 ] && [ ! -s /tmp/ache-cmpmod0.out ] && grep -q "division by zero" /tmp/ache-cmpmod0.err || { echo "FAIL compound modulo zero trap rc=$rc"; exit 1; }
printf 'fn main() { let mut f = 5.5 f %%= 2.0 print(f) }\n' > /tmp/ache-cmpmodfloat.ache
rc=0; ./seed/ache check /tmp/ache-cmpmodfloat.ache 2> /tmp/ache-cmpmodfloat.err || rc=$?
[ $rc -eq 1 ] && grep -qF "operator needs int operands: '%='" /tmp/ache-cmpmodfloat.err || { echo "FAIL float compound modulo rc=$rc"; exit 1; }
check_diff /tmp/ache-cmpmodfloat.ache
emit_diff /tmp/ache-cmpmodfloat.ache
printf 'fn main() { let mut s = "a" s %%= "b" }\n' > /tmp/ache-cmpmodstr.ache
check_diff /tmp/ache-cmpmodstr.ache
emit_diff /tmp/ache-cmpmodstr.ache
# an assignment expression has the type of its target, not always int
printf 'enum E { A(string), B }\nfn main() { let mut s = "a" print(s = "b") print(s += "c") let mut f = 1.5 print(f = 2.5) let mut b = true print(b = false) let mut xs = [1, 2] print(xs[1] += 10) let e = E.A(s = "z") print(match e { E.A(v) => v, E.B => "x" }) }\n' > /tmp/ache-assigntype.ache
./seed/ache emit-c /tmp/ache-assigntype.ache > /tmp/ache-assigntype.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-assigntype /tmp/ache-assigntype.c
[ "$(/tmp/ache-assigntype)" = "b
bc
2.5
0
12
z" ] || { echo "FAIL assignment expression type"; exit 1; }
check_diff /tmp/ache-assigntype.ache
emit_diff /tmp/ache-assigntype.ache
# plain indexed assignment is an expression too: it yields the stored
# value (int and string), it is not a void statement
printf 'fn main() { let mut xs = [1, 2] print(xs[0] = 9) print((xs[1] = 8) + 1) let mut ss = ["a"] print(ss[0] = "z") print((ss[0] = "y") + "!") print(xs[0]) print(ss[0]) }\n' > /tmp/ache-assignidx.ache
./seed/ache emit-c /tmp/ache-assignidx.ache > /tmp/ache-assignidx.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-assignidx /tmp/ache-assignidx.c
[ "$(/tmp/ache-assignidx)" = "9
9
z
y!
9
y" ] || { echo "FAIL indexed assignment expression value"; exit 1; }
check_diff /tmp/ache-assignidx.ache
emit_diff /tmp/ache-assignidx.ache
printf 'enum E { A, B } fn main() { let mut e = E.A print(e = E.B) }\n' > /tmp/ache-assignenum.ache
expect_fail 1 "print enum assignment accepted" ./seed/ache check /tmp/ache-assignenum.ache 2>/dev/null
check_diff /tmp/ache-assignenum.ache
# negative literal patterns work, and duplicate arms are caught by
# value, not spelling: 01 is 1, 1_0 is 10, -0 is 0, 1.50 is 1.5
printf 'fn main() { let x = 0 - 2 print(match x { -2 => "neg2", -1 => "neg1", 0 => "zero", _ => "other" }) let f = 0.0 - 1.5 print(match f { -1.5 => "negf", 1.5 => "posf", _ => "other" }) print(match 3 { 01 => "a", 2 => "b", _ => "c" }) }\n' > /tmp/ache-negpat.ache
./seed/ache emit-c /tmp/ache-negpat.ache > /tmp/ache-negpat.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-negpat /tmp/ache-negpat.c
[ "$(/tmp/ache-negpat)" = "neg2
negf
c" ] || { echo "FAIL negative match pattern"; exit 1; }
./seed/ache parse /tmp/ache-negpat.ache > /tmp/ache-seed.ast
/tmp/ache-parse /tmp/ache-negpat.ache > /tmp/ache-self.ast
diff /tmp/ache-seed.ast /tmp/ache-self.ast
check_diff /tmp/ache-negpat.ache
emit_diff /tmp/ache-negpat.ache
for dup in 'match 1 { 01 => "a", 1 => "b", _ => "c" }' \
           'match 10 { 1_0 => "a", 10 => "b", _ => "c" }' \
           'match 0 { -0 => "a", 0 => "b", _ => "c" }' \
           'match 1.5 { 1.50 => "a", 1.5 => "b", _ => "c" }' \
           'match 0 - 1 { -1 => "a", -01 => "b", _ => "c" }'; do
    printf 'fn main() { print(%s) }\n' "$dup" > /tmp/ache-duppat.ache
    expect_fail 1 "duplicate pattern accepted: $dup" ./seed/ache check /tmp/ache-duppat.ache 2>/dev/null
    check_diff /tmp/ache-duppat.ache
    emit_diff /tmp/ache-duppat.ache
done
# duplicate-arm checking is a hash set, not a scan of previous arms:
# 8000 arms check in milliseconds, and a duplicate at the very end
# is still caught, seed and Ache alike
awk 'BEGIN { printf "fn main() { print(match 1 { "; for (i = 0; i < 8000; i++) printf "%d => %d, ", i, i; printf "_ => 0 }) }\n" }' > /tmp/ache-bigmatch.ache
check_diff /tmp/ache-bigmatch.ache
awk 'BEGIN { printf "fn main() { print(match 1 { "; for (i = 0; i < 8000; i++) printf "%d => %d, ", i, i; printf "42 => 0, _ => 0 }) }\n" }' > /tmp/ache-bigmatchdup.ache
check_diff /tmp/ache-bigmatchdup.ache
emit_diff /tmp/ache-bigmatchdup.ache
# trim builtin: strips space, tab, newline and carriage return
printf 'fn main() { print("[" + trim("  hi there \\t\\n") + "]") print("[" + trim("\\r\\n\\t ") + "]") print("[" + trim("x") + "]") print(len(trim("  a b  "))) }\n' > /tmp/ache-trim.ache
./seed/ache emit-c /tmp/ache-trim.ache > /tmp/ache-trim.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-trim /tmp/ache-trim.c
[ "$(/tmp/ache-trim)" = "[hi there]
[]
[x]
3" ] || { echo "FAIL trim builtin"; exit 1; }
check_diff /tmp/ache-trim.ache
emit_diff /tmp/ache-trim.ache
printf 'fn main() { print(trim(1)) }\n' > /tmp/ache-trimty.ache
expect_fail 1 "trim(int) accepted" ./seed/ache check /tmp/ache-trimty.ache 2>/dev/null
check_diff /tmp/ache-trimty.ache
printf 'fn main() { print(trim("a", "b")) }\n' > /tmp/ache-trimarity.ache
expect_fail 1 "trim arity accepted" ./seed/ache check /tmp/ache-trimarity.ache 2>/dev/null
check_diff /tmp/ache-trimarity.ache
# deep nesting is a clean error in every recursive construct, never a
# crash: call arguments, array literals, index, match, lambda,
# assignment chains, else-if chains and blocks all count against the
# same budget, in the seed and the Ache-written front ends alike
deep_reject() {
    rc=0; ./seed/ache parse "$1" > /tmp/ache-deep.out 2> /tmp/ache-deep.err || rc=$?
    [ $rc -eq 1 ] || { echo "FAIL deep parse rc=$rc: $1"; exit 1; }
    [ ! -s /tmp/ache-deep.out ] || { echo "FAIL deep parse wrote output: $1"; exit 1; }
    grep -q "nesting too deep" /tmp/ache-deep.err || { echo "FAIL deep parse message: $1"; exit 1; }
    rc=0; /tmp/ache-parse "$1" > /tmp/ache-deep.out 2> /tmp/ache-deep.err || rc=$?
    [ $rc -eq 1 ] || { echo "FAIL deep ache-parse rc=$rc: $1"; exit 1; }
    [ ! -s /tmp/ache-deep.out ] || { echo "FAIL deep ache-parse wrote output: $1"; exit 1; }
    check_diff "$1"
    emit_diff "$1"
}
{ printf 'fn f(x: int) -> int { return x }\nfn main() { print('
  i=0; while [ $i -lt 300 ]; do printf 'f('; i=$((i+1)); done; printf '1'
  i=0; while [ $i -lt 300 ]; do printf ')'; i=$((i+1)); done; printf ') }\n'; } > /tmp/ache-deepcall.ache
{ printf 'fn main() { let x = '
  i=0; while [ $i -lt 300 ]; do printf '['; i=$((i+1)); done; printf '1'
  i=0; while [ $i -lt 300 ]; do printf ']'; i=$((i+1)); done; printf ' print(1) }\n'; } > /tmp/ache-deeparray.ache
{ printf 'fn main() { let mut xs = [1] print('
  i=0; while [ $i -lt 300 ]; do printf 'xs['; i=$((i+1)); done; printf '0'
  i=0; while [ $i -lt 300 ]; do printf ']'; i=$((i+1)); done; printf ') }\n'; } > /tmp/ache-deepindex.ache
{ printf 'fn main() { print('
  i=0; while [ $i -lt 300 ]; do printf 'match 1 { _ => '; i=$((i+1)); done; printf '1'
  i=0; while [ $i -lt 300 ]; do printf ' }'; i=$((i+1)); done; printf ') }\n'; } > /tmp/ache-deepmatch.ache
{ printf 'fn main() { let f = '
  i=0; while [ $i -lt 300 ]; do printf '|x| '; i=$((i+1)); done; printf 'x print(1) }\n'; } > /tmp/ache-deeplambda.ache
{ printf 'fn main() { let mut a = 0 '
  i=0; while [ $i -lt 300 ]; do printf 'a = '; i=$((i+1)); done; printf '1 print(a) }\n'; } > /tmp/ache-deepassign.ache
{ printf 'fn main() { '
  i=0; while [ $i -lt 300 ]; do printf 'if false { print(0) } else '; i=$((i+1)); done
  printf '{ print(1) } }\n'; } > /tmp/ache-deepelseif.ache
{ printf 'fn main() { '
  i=0; while [ $i -lt 300 ]; do printf 'if true { '; i=$((i+1)); done; printf 'print(1)'
  i=0; while [ $i -lt 300 ]; do printf ' }'; i=$((i+1)); done; printf ' }\n'; } > /tmp/ache-deepblock.ache
{ printf 'struct P { x: int }\nfn main() { let p = P(1) print(p'
  i=0; while [ $i -lt 600 ]; do printf '.x'; i=$((i+1)); done; printf ') }\n'; } > /tmp/ache-deepfield.ache
{ printf 'fn main() { print(1'
  i=0; while [ $i -lt 600 ]; do printf '+1'; i=$((i+1)); done; printf ') }\n'; } > /tmp/ache-deepbin.ache
{ printf 'fn main() { print(1'
  i=0; while [ $i -lt 600 ]; do printf '?'; i=$((i+1)); done; printf ') }\n'; } > /tmp/ache-deeptry.ache
for f in /tmp/ache-deepcall.ache /tmp/ache-deeparray.ache \
         /tmp/ache-deepfield.ache /tmp/ache-deepbin.ache /tmp/ache-deeptry.ache \
         /tmp/ache-deepindex.ache /tmp/ache-deepmatch.ache \
         /tmp/ache-deeplambda.ache /tmp/ache-deepassign.ache \
         /tmp/ache-deepelseif.ache /tmp/ache-deepblock.ache; do
    deep_reject "$f"
done
# a left-deep chain in a global initializer is parsed iteratively,
# so it reaches check with a very deep tree: registration must not
# infer() it before check_expr's depth guard runs (that overflowed
# the C stack at ~150k terms). Clean rejection, seed and self alike.
{ printf 'let g = 1'; awk 'BEGIN { for (i = 0; i < 200000; i++) printf "+1" }'
  printf '\nfn main() { print(g) }\n'; } > /tmp/ache-deepglobal.ache
check_diff /tmp/ache-deepglobal.ache
emit_diff /tmp/ache-deepglobal.ache
rc=0; ./seed/ache check /tmp/ache-deepglobal.ache > /dev/null 2> /tmp/ache-deepglobal.err || rc=$?
[ $rc -eq 1 ] && grep -q "nesting" /tmp/ache-deepglobal.err || { echo "FAIL deepglobal rc=$rc"; exit 1; }
# many shallow calls in sequence do not accumulate nesting
{ echo 'fn f(x: int) -> int { return x }'; echo 'fn main() {'
  i=0; while [ $i -lt 300 ]; do echo '    print(f(1))'; i=$((i+1)); done; echo '}'; } > /tmp/ache-shallowcalls.ache
./seed/ache check /tmp/ache-shallowcalls.ache > /dev/null
check_diff /tmp/ache-shallowcalls.ache
# CLI validation comes before any file access: an unknown command is
# reported as such even when the named file would not lex, a known
# command with the wrong arity is a usage error, and IO failures are
# exit 2 for every command including info/dump
rc=0; ./seed/ache bogus /tmp/ache-badesc.ache > /dev/null 2> /tmp/ache-cli.err || rc=$?
[ $rc -eq 2 ] || { echo "FAIL unknown command rc=$rc"; exit 1; }
grep -q "unknown command bogus" /tmp/ache-cli.err || { echo "FAIL unknown command message"; exit 1; }
if grep -q "invalid escape" /tmp/ache-cli.err; then echo "FAIL unknown command lexed file first"; exit 1; fi
rc=0; ./seed/ache pack examples/fib.ache > /dev/null 2> /tmp/ache-cli.err || rc=$?
[ $rc -eq 2 ] || { echo "FAIL pack arity rc=$rc"; exit 1; }
grep -q "^usage:" /tmp/ache-cli.err || { echo "FAIL pack arity message"; exit 1; }
rc=0; ./seed/ache check examples/fib.ache extra > /dev/null 2>&1 || rc=$?
[ $rc -eq 2 ] || { echo "FAIL extra argument rc=$rc"; exit 1; }
# the self-hosted tools reject extra arguments the same way,
# instead of silently ignoring everything past the file
for tool in /tmp/ache-lex /tmp/ache-parse /tmp/ache-check /tmp/ache-emit; do
    rc=0; $tool examples/fib.ache extra > /dev/null 2> /tmp/ache-cli.err || rc=$?
    [ $rc -eq 2 ] || { echo "FAIL $tool extra argument rc=$rc"; exit 1; }
    grep -q "^usage:" /tmp/ache-cli.err || { echo "FAIL $tool extra argument message"; exit 1; }
    rc=0; $tool > /dev/null 2> /tmp/ache-cli.err || rc=$?
    [ $rc -eq 2 ] || { echo "FAIL $tool no argument rc=$rc"; exit 1; }
    grep -q "^usage:" /tmp/ache-cli.err || { echo "FAIL $tool no argument message"; exit 1; }
done
for cmd in lex parse check emit-c info dump; do
    rc=0; ./seed/ache $cmd /tmp/ache-no-such-file > /dev/null 2>&1 || rc=$?
    [ $rc -eq 2 ] || { echo "FAIL $cmd missing file rc=$rc"; exit 1; }
done
rc=0; ./seed/ache pack examples/fib.ache /tmp/ache-no-such-dir/out.acheb > /dev/null 2>&1 || rc=$?
[ $rc -eq 2 ] || { echo "FAIL pack unwritable output rc=$rc"; exit 1; }
./seed/ache --help > /tmp/ache-cli.out 2> /tmp/ache-cli.err || { echo "FAIL --help rc"; exit 1; }
grep -q "^usage:" /tmp/ache-cli.out || { echo "FAIL --help output"; exit 1; }
[ ! -s /tmp/ache-cli.err ] || { echo "FAIL --help wrote stderr"; exit 1; }
# --help/--version with extra arguments are usage errors, not
# "unknown command --help"; --version names the build on stdout
for flag in --help -h --version -V; do
    rc=0; ./seed/ache $flag extra > /tmp/ache-cli.out 2> /tmp/ache-cli.err || rc=$?
    [ $rc -eq 2 ] && [ ! -s /tmp/ache-cli.out ] || { echo "FAIL $flag extra rc=$rc"; exit 1; }
    grep -q "^usage:" /tmp/ache-cli.err || { echo "FAIL $flag extra message"; exit 1; }
    if grep -q "unknown command" /tmp/ache-cli.err; then echo "FAIL $flag called unknown"; exit 1; fi
done
./seed/ache --version > /tmp/ache-cli.out 2> /tmp/ache-cli.err || { echo "FAIL --version rc"; exit 1; }
grep -Eq "^ache [0-9]+\.[0-9]+\.[0-9]+" /tmp/ache-cli.out || { echo "FAIL --version output"; cat /tmp/ache-cli.out; exit 1; }
[ ! -s /tmp/ache-cli.err ] || { echo "FAIL --version wrote stderr"; exit 1; }
rc=0; ./seed/ache > /dev/null 2>&1 || rc=$?
[ $rc -eq 2 ] || { echo "FAIL no arguments rc=$rc"; exit 1; }
# pack refuses outputs that would destroy data: the input itself, a
# symlink, a directory; a pre-existing "<out>.tmp" file is not ours
# to truncate either
cp examples/fib.ache /tmp/ache-packself.ache
expect_fail 2 "pack onto input accepted" ./seed/ache pack /tmp/ache-packself.ache /tmp/ache-packself.ache 2>/dev/null
diff examples/fib.ache /tmp/ache-packself.ache
printf 'keep me\n' > /tmp/ache-packtarget.txt
ln -sf /tmp/ache-packtarget.txt /tmp/ache-packlink.acheb
expect_fail 2 "pack onto symlink accepted" ./seed/ache pack examples/fib.ache /tmp/ache-packlink.acheb 2>/dev/null
[ "$(cat /tmp/ache-packtarget.txt)" = "keep me" ] || { echo "FAIL pack symlink target changed"; exit 1; }
expect_fail 2 "pack onto directory accepted" ./seed/ache pack examples/fib.ache /tmp 2>/dev/null
printf 'not yours\n' > /tmp/ache-packtmp.acheb.tmp
./seed/ache pack examples/fib.ache /tmp/ache-packtmp.acheb > /dev/null
[ "$(cat /tmp/ache-packtmp.acheb.tmp)" = "not yours" ] || { echo "FAIL pack clobbered .tmp file"; exit 1; }
./seed/ache info /tmp/ache-packtmp.acheb > /dev/null
# replacing an existing output keeps its permissions, never widens them
chmod 600 /tmp/ache-packtmp.acheb
./seed/ache pack examples/fib.ache /tmp/ache-packtmp.acheb > /dev/null
[ "$(stat -c %a /tmp/ache-packtmp.acheb)" = "600" ] || { echo "FAIL pack widened output permissions"; exit 1; }
# map_keys builtin: every key once, sorted, so iteration is deterministic
printf 'fn main() { let mut counts = map_new() map_set(counts, "banana", 2) map_set(counts, "apple", 5) map_set(counts, "cherry", 1) map_set(counts, "apple", 7) print(join(map_keys(counts), ",")) for k in map_keys(counts) { print(k + "=" + str(map_get(counts, k))) } print(len(map_keys(map_new()))) }\n' > /tmp/ache-mapkeys.ache
./seed/ache emit-c /tmp/ache-mapkeys.ache > /tmp/ache-mapkeys.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-mapkeys /tmp/ache-mapkeys.c
[ "$(/tmp/ache-mapkeys)" = "apple,banana,cherry
apple=7
banana=2
cherry=1
0" ] || { echo "FAIL map_keys builtin"; exit 1; }
# the map hash is seeded per process, so precomputed colliding keys
# cannot force quadratic probing; observable behavior must not depend
# on the seed, and ACHE_HASH_SEED pins it for reproducibility
grep -q '/dev/urandom' /tmp/ache-mapkeys.c || { echo "FAIL map hash seed missing"; exit 1; }
[ "$(ACHE_HASH_SEED=1 /tmp/ache-mapkeys)" = "$(ACHE_HASH_SEED=999999 /tmp/ache-mapkeys)" ] || { echo "FAIL map behavior depends on hash seed"; exit 1; }
[ "$(/tmp/ache-mapkeys)" = "$(/tmp/ache-mapkeys)" ] || { echo "FAIL map behavior unstable across runs"; exit 1; }
check_diff /tmp/ache-mapkeys.ache
emit_diff /tmp/ache-mapkeys.ache
printf 'fn main() { print(map_keys(1)) }\n' > /tmp/ache-mapkeysty.ache
expect_fail 1 "map_keys(int) accepted" ./seed/ache check /tmp/ache-mapkeysty.ache 2>/dev/null
check_diff /tmp/ache-mapkeysty.ache
printf 'fn main() { let mut m = map_new() print(map_keys(m, m)) }\n' > /tmp/ache-mapkeysarity.ache
expect_fail 1 "map_keys arity accepted" ./seed/ache check /tmp/ache-mapkeysarity.ache 2>/dev/null
check_diff /tmp/ache-mapkeysarity.ache
# map growth across many doublings, then updating every existing key:
# updates must not lose entries or grow the map, and the old tables
# are freed on grow (the sum pins the values, map_len pins the count)
printf 'fn main() { let mut m = map_new() for i in 0..5000 { map_set(m, "k" + str(i), i) } for i in 0..5000 { map_set(m, "k" + str(i), i * 2) } let mut sum = 0 for i in 0..5000 { sum = sum + map_get(m, "k" + str(i)) } print(sum) print(map_len(m)) }\n' > /tmp/ache-mapgrow.ache
./seed/ache emit-c /tmp/ache-mapgrow.ache > /tmp/ache-mapgrow.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-mapgrow /tmp/ache-mapgrow.c
[ "$(/tmp/ache-mapgrow)" = "24995000
5000" ] || { echo "FAIL map grow/update"; exit 1; }
emit_diff /tmp/ache-mapgrow.ache
# match arms may return arrays and maps, not only scalars
printf 'fn main() { let x = 2 let ys = match x { 1 => [10, 20], _ => [30, 40, 50] } print(len(ys)) print(ys[2]) let ss = match x { 2 => ["a", "b"], _ => ["c"] } print(join(ss, "-")) let mut m = match x { 2 => map_new(), _ => map_new() } map_set(m, "k", 9) print(map_get(m, "k")) }\n' > /tmp/ache-matcharr.ache
./seed/ache emit-c /tmp/ache-matcharr.ache > /tmp/ache-matcharr.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-matcharr /tmp/ache-matcharr.c
[ "$(/tmp/ache-matcharr)" = "3
50
a-b
9" ] || { echo "FAIL match array/map result"; exit 1; }
check_diff /tmp/ache-matcharr.ache
emit_diff /tmp/ache-matcharr.ache
# join copies at an offset, never rescans the accumulated string
printf 'fn main() { let mut parts = split("", ",") for i in 0..1000 { push(parts, "ab") } let s = join(parts, "-") print(len(s)) print(slice(s, 0, 8)) print(slice(s, len(s) - 5, len(s))) print(join(split("", ","), "-") == "") }\n' > /tmp/ache-join.ache
./seed/ache emit-c /tmp/ache-join.ache > /tmp/ache-join.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-join /tmp/ache-join.c
[ "$(/tmp/ache-join)" = "2999
ab-ab-ab
ab-ab
1" ] || { echo "FAIL join builtin"; exit 1; }
check_diff /tmp/ache-join.ache
emit_diff /tmp/ache-join.ache
# arguments, array elements and index operands evaluate left to
# right, never in the C compiler's order: a read before a side
# effect sees the old value, nested calls keep their order, and
# map_set stores the value under the key evaluated before it
printf 'struct P { x: int, y: int }\nlet mut n = 0\nlet mut x = 10\nlet mut xs = [10, 20]\nfn next() -> int { n = n + 1 return n }\nfn pair(a: int, b: int) -> int { return a * 10 + b }\nfn bump() -> int { x = 99 return 1 }\nfn reseat() -> int { xs = [99, 99] return 0 }\nfn key() -> string { n = n + 1 return "k" + str(n) }\nfn main() { print(pair(next(), next())) let ys = [next(), next(), next()] print(ys[0] * 100 + ys[1] * 10 + ys[2]) print(pair(x, bump())) print(x) let p = P(next(), next()) print(p.x * 10 + p.y) print(pair(pair(next(), next()), next())) print(xs[reseat()]) let mut m = map_new() map_set(m, key(), next()) print(join(map_keys(m), ",")) print(map_get(m, "k11")) print(slice("abcdef", next() - 13, next() - 10)) }\n' > /tmp/ache-argorder.ache
./seed/ache emit-c /tmp/ache-argorder.ache > /tmp/ache-argorder.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-argorder /tmp/ache-argorder.c
[ "$(/tmp/ache-argorder)" = "12
345
101
99
67
900
10
k11
12
abcd" ] || { echo "FAIL argument evaluation order"; exit 1; }
check_diff /tmp/ache-argorder.ache
emit_diff /tmp/ache-argorder.ache
# binary operands evaluate left to right too; && and || still
# short-circuit, so the right side of a decided || never runs
printf 'let mut n = 0\nlet mut x = 10\nfn next() -> int { n = n + 1 return n }\nfn bump() -> int { x = 99 return 1 }\nfn word() -> string { n = n + 1 return str(n) }\nfn main() { print(x + bump()) print(next() * 10 + next()) print(word() + word()) print(next() < next()) print(x == bump()) print(next() / next()) print(true || bump() == 1) print(x) }\n' > /tmp/ache-binorder.ache
./seed/ache emit-c /tmp/ache-binorder.ache > /tmp/ache-binorder.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-binorder /tmp/ache-binorder.c
[ "$(/tmp/ache-binorder)" = "11
12
34
1
0
0
1
99" ] || { echo "FAIL binary operand evaluation order"; exit 1; }
check_diff /tmp/ache-binorder.ache
emit_diff /tmp/ache-binorder.ache
# a literal xor must compile under -Werror: bare 2LL ^ 1LL in the
# generated C trips gcc -Wxor-used-as-pow
printf 'let g = 2 ^ 1\nlet mut n = 0\nfn next() -> int { n = n + 1 return n }\nfn main() { print(2 ^ 1) print(5 ^ 3) print(g) print(-5 ^ 3) print(next() ^ next()) }\n' > /tmp/ache-xorlit.ache
./seed/ache emit-c /tmp/ache-xorlit.ache > /tmp/ache-xorlit.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-xorlit /tmp/ache-xorlit.c
[ "$(/tmp/ache-xorlit)" = "3
6
3
-8
3" ] || { echo "FAIL literal xor"; exit 1; }
check_diff /tmp/ache-xorlit.ache
emit_diff /tmp/ache-xorlit.ache
# legal Ache that looks like a C bug must still compile under
# -Werror: self-comparisons, a self-assignment and a baseless
# recursive function (dead until called) trip
# -Wtautological-compare, -Wself-assign (clang) and
# -Winfinite-recursion in the generated C
printf 'fn f(n: int) -> int { return f(n + 1) }\nfn main() { let mut x = 5 let b = true x = x print(x == x) print(x < x) print(b == b) print(x) print(1) }\n' > /tmp/ache-selfcmp.ache
./seed/ache emit-c /tmp/ache-selfcmp.ache > /tmp/ache-selfcmp.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-selfcmp /tmp/ache-selfcmp.c
[ "$(/tmp/ache-selfcmp)" = "1
0
1
5
1" ] || { echo "FAIL self-comparison"; exit 1; }
check_diff /tmp/ache-selfcmp.ache
emit_diff /tmp/ache-selfcmp.ache
# a constant out-of-bounds byte_at/slice is a runtime trap, not
# a compile error: inlined into main, the C compiler can prove
# the access out of bounds and -Werror array-bounds would
# reject generated C for a program check accepted
printf 'fn main() { print(byte_at("ab", 5)) }\n' > /tmp/ache-oob1.ache
./seed/ache emit-c /tmp/ache-oob1.ache > /tmp/ache-oob1.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-oob1 /tmp/ache-oob1.c
rc=0; err=$($TO /tmp/ache-oob1 2>&1 >/dev/null) || rc=$?
[ $rc -eq 1 ] && [ "$err" = "byte index out of bounds" ] || { echo "FAIL const byte_at oob rc=$rc err=$err"; exit 1; }
emit_diff /tmp/ache-oob1.ache
printf 'fn main() { print(slice("ab", 0, 5)) }\n' > /tmp/ache-oob2.ache
./seed/ache emit-c /tmp/ache-oob2.ache > /tmp/ache-oob2.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-oob2 /tmp/ache-oob2.c
rc=0; err=$($TO /tmp/ache-oob2 2>&1 >/dev/null) || rc=$?
[ $rc -eq 1 ] && [ "$err" = "slice out of bounds" ] || { echo "FAIL const slice oob rc=$rc err=$err"; exit 1; }
emit_diff /tmp/ache-oob2.ache
# str_float is the shortest string that parses back to the same
# float; parse_float is strict (no hex, no underscores, no partial
# parses) and reports bad input as NaN, detectable with x != x
printf 'fn main() { print(str_float(0.1)) print(str_float(1.5)) print(str_float(100.0)) print(str_float(0.0001)) print(str_float(0.00001)) print(str_float(123456789.25)) print(parse_float("2.5") + parse_float(" .5e2 ")) print(str_float(parse_float("1e16"))) print(str_float(parse_float("-0.0"))) print(str_float(parse_float("inf"))) print(str_float(parse_float("-inf"))) print(str_float(parse_float("nan"))) let a = parse_float("1_0") print(a != a) let b = parse_float("0x10") print(b != b) let c = parse_float("1e") print(c != c) let d = parse_float("") print(d != d) print(str_float(parse_float("1e999"))) print(parse_float(str_float(0.1)) == 0.1) }\n' > /tmp/ache-floats.ache
./seed/ache emit-c /tmp/ache-floats.ache > /tmp/ache-floats.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-floats /tmp/ache-floats.c
[ "$(/tmp/ache-floats)" = "0.1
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
check_diff /tmp/ache-floats.ache
emit_diff /tmp/ache-floats.ache
# powers of two have an asymmetric round-trip interval: the
# nearest 16-digit decimal misses it, the neighbour one last-digit
# step away lands inside, so 17 digits would not be shortest
printf 'fn main() { print(str_float(7.120236347223045e-307)) print(str_float(-7.120236347223045e-307)) print(str_float(5.858190679279809e-244)) print(parse_float(str_float(7.120236347223045e-307)) == 7.120236347223045e-307) }\n' > /tmp/ache-floatpow2.ache
./seed/ache emit-c /tmp/ache-floatpow2.ache > /tmp/ache-floatpow2.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-floatpow2 /tmp/ache-floatpow2.c
[ "$(/tmp/ache-floatpow2)" = "7.120236347223045e-307
-7.120236347223045e-307
5.858190679279809e-244
1" ] || { echo "FAIL str_float power of two"; /tmp/ache-floatpow2; exit 1; }
emit_diff /tmp/ache-floatpow2.ache
# print and eprint keep their order when both streams land in
# one file: stdout is fully buffered there, stderr is not, so
# eprint flushes stdout before writing
printf 'fn main() { print("out1") eprint("err1") print("out2") eprint(42) }\n' > /tmp/ache-eprintorder.ache
./seed/ache emit-c /tmp/ache-eprintorder.ache > /tmp/ache-eprintorder.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-eprintorder /tmp/ache-eprintorder.c
/tmp/ache-eprintorder > /tmp/ache-eprintorder.out 2>&1
[ "$(cat /tmp/ache-eprintorder.out)" = "out1
err1
out2
42" ] || { echo "FAIL print/eprint order"; cat /tmp/ache-eprintorder.out; exit 1; }
emit_diff /tmp/ache-eprintorder.ache
# parse_int is strict like parse_float: surrounding whitespace and a
# sign are fine, anything else traps instead of silently returning a
# partial or saturated value; parse_float accepts +inf like -inf
printf 'fn main() { print(parse_int("42")) print(parse_int(" -7 ")) print(parse_int("+8")) print(parse_int("9223372036854775807")) print(parse_int("-9223372036854775808")) print(parse_int("00012")) print(str_float(parse_float("+inf"))) }\n' > /tmp/ache-parseint.ache
./seed/ache emit-c /tmp/ache-parseint.ache > /tmp/ache-parseint.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-parseint /tmp/ache-parseint.c
[ "$(/tmp/ache-parseint)" = "42
-7
8
9223372036854775807
-9223372036854775808
12
inf" ] || { echo "FAIL parse_int valid"; exit 1; }
check_diff /tmp/ache-parseint.ache
emit_diff /tmp/ache-parseint.ache
for bad_int in '' 'abc' '42abc' '0x10' '1_0' '4 2' '-' '+' '9223372036854775808' '-9223372036854775809' '99999999999999999999999'; do
    printf 'fn main() { print(parse_int("%s")) }\n' "$bad_int" > /tmp/ache-parseint.ache
    ./seed/ache emit-c /tmp/ache-parseint.ache > /tmp/ache-parseint.c
    cc -O2 -Wall -Wextra -Werror -o /tmp/ache-parseint /tmp/ache-parseint.c
    rc=0; err=$(/tmp/ache-parseint 2>&1 >/dev/null) || rc=$?
    [ $rc -eq 1 ] || { echo "FAIL parse_int($bad_int) rc=$rc"; exit 1; }
    case "$err" in "parse_int: "*) ;; *) echo "FAIL parse_int($bad_int) err=$err"; exit 1;; esac
done
printf 'fn main() { print(str_float(1)) }\n' > /tmp/ache-strfloatty.ache
expect_fail 1 "str_float(int) accepted" ./seed/ache check /tmp/ache-strfloatty.ache 2>/dev/null
check_diff /tmp/ache-strfloatty.ache
printf 'fn main() { print(parse_float(1.5)) }\n' > /tmp/ache-parsefloatty.ache
expect_fail 1 "parse_float(float) accepted" ./seed/ache check /tmp/ache-parsefloatty.ache 2>/dev/null
check_diff /tmp/ache-parsefloatty.ache
printf 'fn main() { print(parse_float("1", "2")) }\n' > /tmp/ache-parsefloatarity.ache
expect_fail 1 "parse_float arity accepted" ./seed/ache check /tmp/ache-parsefloatarity.ache 2>/dev/null
check_diff /tmp/ache-parsefloatarity.ache
# a trapping literal operand still sequences: the left trap fires
# before the right side runs, and a struct assignment expression
# keeps its type name when it becomes a sequenced argument
printf 'fn t(n: int) -> int { print(n) return n }\nfn add2(a: int, b: int) -> int { return a + b }\nfn main() { print(add2(1 / 0, t(2))) }\n' > /tmp/ache-traporder.ache
./seed/ache emit-c /tmp/ache-traporder.ache > /tmp/ache-traporder.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-traporder /tmp/ache-traporder.c
expect_fail 1 "trap order ran" /tmp/ache-traporder > /tmp/ache-traporder.out 2> /tmp/ache-traporder.err
[ ! -s /tmp/ache-traporder.out ] || { echo "FAIL right side ran before left trap"; exit 1; }
grep -q "division by zero" /tmp/ache-traporder.err || { echo "FAIL trap order message"; exit 1; }
emit_diff /tmp/ache-traporder.ache
printf 'struct Point { x: int, y: int }\nlet mut n = 0\nfn next() -> int { n = n + 1 return n }\nfn take(p: Point, k: int) -> int { return p.x * 10 + p.y + k }\nfn main() { let mut q = Point(0, 0) let p = Point(3, 4) print(take(q = p, next())) print(take(match next() { 2 => q = Point(5, 6), _ => Point(9, 9) }, next())) }\n' > /tmp/ache-assignarg.ache
./seed/ache emit-c /tmp/ache-assignarg.ache > /tmp/ache-assignarg.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-assignarg /tmp/ache-assignarg.c
[ "$(/tmp/ache-assignarg)" = "35
59" ] || { echo "FAIL struct assignment argument"; exit 1; }
check_diff /tmp/ache-assignarg.ache
emit_diff /tmp/ache-assignarg.ache
# fields builtin: split on any run of whitespace, no empty pieces
printf '%s\n' 'fn main() { print(join(fields("  alpha  beta\tgamma\n delta  "), ",")) print(len(fields(""))) print(len(fields("   \t\n "))) print(join(fields("solo"), ",")) let mut ws = fields("a b") push(ws, "c") print(join(ws, "-")) }' > /tmp/ache-fields.ache
./seed/ache emit-c /tmp/ache-fields.ache > /tmp/ache-fields.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-fields /tmp/ache-fields.c
[ "$(/tmp/ache-fields)" = "alpha,beta,gamma,delta
0
0
solo
a-b-c" ] || { echo "FAIL fields builtin"; exit 1; }
check_diff /tmp/ache-fields.ache
emit_diff /tmp/ache-fields.ache
printf 'fn main() { print(fields(1)) }\n' > /tmp/ache-fieldsty.ache
expect_fail 1 "fields(int) accepted" ./seed/ache check /tmp/ache-fieldsty.ache 2>/dev/null
check_diff /tmp/ache-fieldsty.ache
printf 'fn main() { print(fields("a", "b")) }\n' > /tmp/ache-fieldsarity.ache
expect_fail 1 "fields arity accepted" ./seed/ache check /tmp/ache-fieldsarity.ache 2>/dev/null
check_diff /tmp/ache-fieldsarity.ache
printf 'fn fields(s: string) -> int { return 1 }\nfn main() { print(fields("a")) }\n' > /tmp/ache-fieldsreserved.ache
expect_fail 1 "fields redefinition accepted" ./seed/ache check /tmp/ache-fieldsreserved.ache 2>/dev/null
check_diff /tmp/ache-fieldsreserved.ache
# for over an array snapshots the elements at entry: pushing inside
# the body does not extend the iteration (and cannot make it endless),
# and no other mutation in the body changes what the loop sees either.
# The mutations still happen to the array itself, as the lengths and
# final contents below show
printf 'fn main() { let mut xs = [1, 2, 3] let mut n = 0 for x in xs { n += 1 push(xs, 9) } print(n) print(len(xs)) let mut ws = ["a", "b"] let mut m = 0 for w in ws { m += 1 push(ws, "z") } print(m) print(len(ws)) for x in xs { print(x) } }\n' > /tmp/ache-forsnap.ache
./seed/ache emit-c /tmp/ache-forsnap.ache > /tmp/ache-forsnap.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-forsnap /tmp/ache-forsnap.c
[ "$(/tmp/ache-forsnap)" = "3
6
2
4
1
2
3
9
9
9" ] || { echo "FAIL for length snapshot"; exit 1; }
check_diff /tmp/ache-forsnap.ache
emit_diff /tmp/ache-forsnap.ache
# removing the head each round still visits every original element
# in order and drains the array (a length-only snapshot would skip
# elements as they shift down, then read past the end)
printf 'fn main() { let mut xs = [10, 20, 30, 40, 50] for x in xs { print(x) remove_at(xs, 0) } print(len(xs)) }\n' > /tmp/ache-forsnap-rm.ache
./seed/ache emit-c /tmp/ache-forsnap-rm.ache > /tmp/ache-forsnap-rm.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-forsnap-rm /tmp/ache-forsnap-rm.c
[ "$(/tmp/ache-forsnap-rm)" = "10
20
30
40
50
0" ] || { echo "FAIL for snapshot remove_at"; /tmp/ache-forsnap-rm; exit 1; }
check_diff /tmp/ache-forsnap-rm.ache
emit_diff /tmp/ache-forsnap-rm.ache
# inserting at the head each round does not feed the new elements
# back into the loop: only the originals are visited, even though
# the array itself grows to three 99s in front of them
printf 'fn main() { let mut xs = [10, 20, 30] for x in xs { print(x) insert(xs, 0, 99) } print(len(xs)) print(xs[0]) }\n' > /tmp/ache-forsnap-insert.ache
./seed/ache emit-c /tmp/ache-forsnap-insert.ache > /tmp/ache-forsnap-insert.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-forsnap-insert /tmp/ache-forsnap-insert.c
[ "$(/tmp/ache-forsnap-insert)" = "10
20
30
6
99" ] || { echo "FAIL for snapshot insert"; /tmp/ache-forsnap-insert; exit 1; }
check_diff /tmp/ache-forsnap-insert.ache
emit_diff /tmp/ache-forsnap-insert.ache
# clearing and regrowing the array on the first round does not
# cut the loop short or leak the new elements in: the remaining
# originals are still visited (a live view would visit 7, 80, 90)
printf 'fn main() { let mut xs = [7, 8, 9] let mut n = 0 for x in xs { print(x) if n == 0 { clear(xs) push(xs, 70) push(xs, 80) push(xs, 90) } n += 1 } print(len(xs)) print(xs[0]) }\n' > /tmp/ache-forsnap-clear.ache
./seed/ache emit-c /tmp/ache-forsnap-clear.ache > /tmp/ache-forsnap-clear.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-forsnap-clear /tmp/ache-forsnap-clear.c
[ "$(/tmp/ache-forsnap-clear)" = "7
8
9
3
70" ] || { echo "FAIL for snapshot clear"; /tmp/ache-forsnap-clear; exit 1; }
check_diff /tmp/ache-forsnap-clear.ache
emit_diff /tmp/ache-forsnap-clear.ache
# swap, index assignment, pop, truncate and push in successive
# rounds: the loop still walks the entry elements in order, while
# the array itself ends up as [99, 77] with 10 popped along the way
printf 'fn main() { let mut xs = [10, 20, 30, 40, 50] let mut n = 0 let mut popped = 0 for x in xs { print(x) if n == 0 { swap(xs, 0, 4) } if n == 1 { xs[0] = 99 } if n == 2 { popped = pop(xs) } if n == 3 { truncate(xs, 1) } if n == 4 { push(xs, 77) } n += 1 } print(len(xs)) print(xs[0]) print(xs[1]) print(popped) }\n' > /tmp/ache-forsnap-mutate.ache
./seed/ache emit-c /tmp/ache-forsnap-mutate.ache > /tmp/ache-forsnap-mutate.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-forsnap-mutate /tmp/ache-forsnap-mutate.c
[ "$(/tmp/ache-forsnap-mutate)" = "10
20
30
40
50
2
99
77
10" ] || { echo "FAIL for snapshot mutate"; /tmp/ache-forsnap-mutate; exit 1; }
check_diff /tmp/ache-forsnap-mutate.ache
emit_diff /tmp/ache-forsnap-mutate.ache
# nested loops over the same array: the outer loop keeps its entry
# snapshot, while each inner entry snapshots the array as it then
# stands. The first inner round removes 10, so that inner loop
# still prints 110 (its snapshot predates the removal) but the
# later inner loops start from [20, 30]; the outer loop still
# visits 10, 20, 30 even though the array ends with length 2
printf 'fn main() { let mut xs = [10, 20, 30] let mut n = 0 for x in xs { print(x) for y in xs { print(y + 100) if n == 0 { remove_at(xs, 0) } n += 1 } } print(len(xs)) }\n' > /tmp/ache-forsnap-nested.ache
./seed/ache emit-c /tmp/ache-forsnap-nested.ache > /tmp/ache-forsnap-nested.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-forsnap-nested /tmp/ache-forsnap-nested.c
[ "$(/tmp/ache-forsnap-nested)" = "10
110
120
130
20
120
130
30
120
130
2" ] || { echo "FAIL for snapshot nested"; /tmp/ache-forsnap-nested; exit 1; }
check_diff /tmp/ache-forsnap-nested.ache
emit_diff /tmp/ache-forsnap-nested.ache
# a return inside nested for-in loops frees both snapshots,
# innermost first, after evaluating the returned value
printf 'fn search() -> int { let mut xs = [10, 20, 30] for x in xs { for y in xs { if y == 20 { return x + y } } } return 0 - 1 } fn main() { print(search()) print(search()) }\n' > /tmp/ache-forsnap-ret.ache
./seed/ache emit-c /tmp/ache-forsnap-ret.ache > /tmp/ache-forsnap-ret.c
grep -q "free(_a1->data); free(_a1); free(_a0->data); free(_a0); return _r;" /tmp/ache-forsnap-ret.c || { echo "FAIL for snapshot return frees"; exit 1; }
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-forsnap-ret /tmp/ache-forsnap-ret.c
[ "$(/tmp/ache-forsnap-ret)" = "30
30" ] || { echo "FAIL for snapshot return"; /tmp/ache-forsnap-ret; exit 1; }
check_diff /tmp/ache-forsnap-ret.ache
emit_diff /tmp/ache-forsnap-ret.ache
# the same element snapshot holds for string arrays
printf 'fn main() { let mut ws = ["red", "green", "blue", "gold"] for w in ws { print(w) remove_at(ws, 0) } print(len(ws)) }\n' > /tmp/ache-forsnap-str.ache
./seed/ache emit-c /tmp/ache-forsnap-str.ache > /tmp/ache-forsnap-str.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-forsnap-str /tmp/ache-forsnap-str.c
[ "$(/tmp/ache-forsnap-str)" = "red
green
blue
gold
0" ] || { echo "FAIL for snapshot string remove_at"; /tmp/ache-forsnap-str; exit 1; }
check_diff /tmp/ache-forsnap-str.ache
emit_diff /tmp/ache-forsnap-str.ache
# an empty array runs the body zero times and snapshots nothing
printf 'fn main() { let mut xs = [] let mut n = 0 for x in xs { n += 1 print(x) } print(n) print(len(xs)) }\n' > /tmp/ache-forsnap-empty.ache
./seed/ache emit-c /tmp/ache-forsnap-empty.ache > /tmp/ache-forsnap-empty.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-forsnap-empty /tmp/ache-forsnap-empty.c
[ "$(/tmp/ache-forsnap-empty)" = "0
0" ] || { echo "FAIL for snapshot empty"; /tmp/ache-forsnap-empty; exit 1; }
check_diff /tmp/ache-forsnap-empty.ache
emit_diff /tmp/ache-forsnap-empty.ache
# env_get/env_has: missing reads as "" without trapping; env_has
# distinguishes missing from set-but-empty
printf 'fn main() { print(env_get("ACHE_TEST_SET")) print(env_has("ACHE_TEST_SET")) print(len(env_get("ACHE_TEST_EMPTY"))) print(env_has("ACHE_TEST_EMPTY")) print(len(env_get("ACHE_TEST_MISSING_XYZ"))) print(env_has("ACHE_TEST_MISSING_XYZ")) }\n' > /tmp/ache-env.ache
./seed/ache emit-c /tmp/ache-env.ache > /tmp/ache-env.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-env /tmp/ache-env.c
[ "$(ACHE_TEST_SET=hello ACHE_TEST_EMPTY= /tmp/ache-env)" = "hello
1
0
1
0
0" ] || { echo "FAIL env builtins"; exit 1; }
check_diff /tmp/ache-env.ache
emit_diff /tmp/ache-env.ache
reject "env_get int arg" 'fn main() { print(env_get(1)) }'
check_diff /tmp/ache-reject.ache
reject "env_has arity" 'fn main() { print(env_has("A", "B")) }'
check_diff /tmp/ache-reject.ache
reject "env_get redefinition" 'fn env_get(s: string) -> string { return s } fn main() { print(env_get("A")) }'
check_diff /tmp/ache-reject.ache
# append_file: creates, then appends without truncating; failure is
# false, not a trap (same contract as write_file)
printf 'fn main() { print(write_file("/tmp/ache-append.txt", "one\\n")) print(append_file("/tmp/ache-append.txt", "two\\n")) print(append_file("/tmp/ache-append.txt", "three\\n")) print(read_file("/tmp/ache-append.txt")) print(append_file("/tmp/ache-no-such-dir/x.txt", "x")) }\n' > /tmp/ache-append.ache
./seed/ache emit-c /tmp/ache-append.ache > /tmp/ache-append.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-append /tmp/ache-append.c
[ "$(/tmp/ache-append)" = "1
1
1
one
two
three

0" ] || { echo "FAIL append_file builtin"; exit 1; }
check_diff /tmp/ache-append.ache
emit_diff /tmp/ache-append.ache
reject "append_file int arg" 'fn main() { print(append_file("/tmp/x", 1)) }'
check_diff /tmp/ache-reject.ache
reject "append_file arity" 'fn main() { print(append_file("/tmp/x")) }'
check_diff /tmp/ache-reject.ache
reject "append_file redefinition" 'fn append_file(p: string, d: string) -> bool { return true } fn main() { print(append_file("a", "b")) }'
check_diff /tmp/ache-reject.ache
# write_bytes: binary output strings cannot hold (NUL included);
# IO failure is false like write_file, an empty array writes an
# empty file. make_executable adds execute bits and reports a
# missing file as false.
printf 'fn main() { print(write_bytes("/tmp/ache-bytes.bin", [0, 1, 255, 65, 0, 10])) print(write_bytes("/tmp/ache-no-such-dir/x.bin", [1])) print(write_bytes("/tmp/ache-empty.bin", [])) print(write_file("/tmp/ache-script.sh", "#!/bin/sh\\necho from-script\\n")) print(make_executable("/tmp/ache-script.sh")) print(make_executable("/tmp/ache-no-such-file")) }\n' > /tmp/ache-bytes.ache
./seed/ache emit-c /tmp/ache-bytes.ache > /tmp/ache-bytes.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-bytes /tmp/ache-bytes.c
[ "$(/tmp/ache-bytes)" = "1
0
1
1
1
0" ] || { echo "FAIL write_bytes/make_executable builtin"; exit 1; }
[ "$(od -An -tu1 /tmp/ache-bytes.bin | tr -s ' ')" = " 0 1 255 65 0 10" ] || { echo "FAIL write_bytes content"; exit 1; }
[ ! -s /tmp/ache-empty.bin ] || { echo "FAIL write_bytes empty"; exit 1; }
[ "$(/tmp/ache-script.sh)" = "from-script" ] || { echo "FAIL make_executable did not chmod +x"; exit 1; }
check_diff /tmp/ache-bytes.ache
emit_diff /tmp/ache-bytes.ache
# a byte outside 0..255 is a program bug: it traps before the file
# is touched, so the previous content survives
printf 'fn main() { print(write_file("/tmp/ache-bytes-keep.bin", "keep")) print(write_bytes("/tmp/ache-bytes-keep.bin", [65, 256])) }\n' > /tmp/ache-bytes-bad.ache
./seed/ache emit-c /tmp/ache-bytes-bad.ache > /tmp/ache-bytes-bad.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-bytes-bad /tmp/ache-bytes-bad.c
rc=0; /tmp/ache-bytes-bad > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL write_bytes bad byte rc=$rc"; exit 1; }
[ "$(cat /tmp/ache-bytes-keep.bin)" = "keep" ] || { echo "FAIL write_bytes bad byte truncated file"; exit 1; }
emit_diff /tmp/ache-bytes-bad.ache
reject "write_bytes string arg" 'fn main() { print(write_bytes("/tmp/x", "abc")) }'
check_diff /tmp/ache-reject.ache
reject "write_bytes arity" 'fn main() { print(write_bytes("/tmp/x")) }'
check_diff /tmp/ache-reject.ache
reject "write_bytes redefinition" 'fn write_bytes(p: string, b: int) -> bool { return true } fn main() { print(write_bytes("a", [1])) }'
check_diff /tmp/ache-reject.ache
reject "make_executable int arg" 'fn main() { print(make_executable(1)) }'
check_diff /tmp/ache-reject.ache
reject "make_executable arity" 'fn main() { print(make_executable("a", "b")) }'
check_diff /tmp/ache-reject.ache
reject "make_executable redefinition" 'fn make_executable(p: string) -> bool { return true } fn main() { print(make_executable("a")) }'
check_diff /tmp/ache-reject.ache
# sort: int array in place, ascending; duplicates, negatives and
# near-int64 extremes (comparator must not subtract); empty and
# single-element arrays are no-ops; aliases see the sorted order
printf 'fn main() { let mut xs = [5, -1, 3, 3, 0, 9223372036854775807 - 1, -9223372036854775807] sort(xs) for x in xs { print(x) } let mut empty = [] sort(empty) print(len(empty)) let mut one = [42] sort(one) print(one[0]) let mut ys = [3, 1, 2] let zs = ys sort(ys) print(zs[0]) print(zs[2]) }\n' > /tmp/ache-sort.ache
./seed/ache emit-c /tmp/ache-sort.ache > /tmp/ache-sort.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-sort /tmp/ache-sort.c
[ "$(/tmp/ache-sort)" = "-9223372036854775807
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
check_diff /tmp/ache-sort.ache
emit_diff /tmp/ache-sort.ache
reject "sort string array" 'fn main() { let mut xs = ["b", "a"] sort(xs) }'
check_diff /tmp/ache-reject.ache
reject "sort immutable" 'fn main() { let xs = [2, 1] sort(xs) }'
check_diff /tmp/ache-reject.ache
reject "sort temporary" 'fn main() { sort([2, 1]) }'
check_diff /tmp/ache-reject.ache
reject "sort arity" 'fn main() { let mut xs = [2, 1] sort(xs, xs) }'
check_diff /tmp/ache-reject.ache
reject "sort int arg" 'fn main() { let mut x = 1 sort(x) }'
check_diff /tmp/ache-reject.ache
reject "sort redefinition" 'fn sort(xs: int) { } fn main() { }'
check_diff /tmp/ache-reject.ache
reject "sort is void" 'fn main() { let mut xs = [2, 1] print(sort(xs)) }'
check_diff /tmp/ache-reject.ache
# read_line keeps the trailing newline so an empty line ("\n") is
# distinct from EOF (""); read_stdin takes the rest. NUL traps.
printf 'fn main() { let a = read_line() print(len(a)) print(a) let b = read_line() print(len(b)) let c = read_stdin() print(len(c)) print(c) print(len(read_line())) }\n' > /tmp/ache-stdin.ache
./seed/ache emit-c /tmp/ache-stdin.ache > /tmp/ache-stdin.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-stdin /tmp/ache-stdin.c
[ "$(printf 'hello\n\nlast-no-newline' | /tmp/ache-stdin)" = "6
hello

1
15
last-no-newline
0" ] || { echo "FAIL read_line/read_stdin"; exit 1; }
[ "$(printf '' | /tmp/ache-stdin)" = "0

0
0

0" ] || { echo "FAIL read_line EOF"; exit 1; }
rc=0; printf 'a\0b\n' | /tmp/ache-stdin > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL read_line NUL rc=$rc"; exit 1; }
# /dev/stdin, /dev/stdout, /dev/stderr name the standard streams:
# read_file("/dev/stdin") continues where read_line stopped instead
# of skipping its buffer, and write_file("/dev/stdout") interleaves
# with print instead of overwriting it when redirected. The wrong
# direction is refused: writing /dev/stdin must not truncate the
# input file, reading /dev/stdout is an IO error.
printf 'fn main() { let a = read_line() print(a) let rest = read_file("/dev/stdin") print(len(rest)) print(rest) }\n' > /tmp/ache-alias-in.ache
./seed/ache emit-c /tmp/ache-alias-in.ache > /tmp/ache-alias-in.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-alias-in /tmp/ache-alias-in.c
[ "$(printf 'line1\nrest-here\n' | /tmp/ache-alias-in)" = "line1

10
rest-here" ] || { echo "FAIL read_file /dev/stdin after read_line"; exit 1; }
printf 'fn main() { print("first") print(write_file("/dev/stdout", "second\\n")) print(append_file("/dev/stderr", "to-err\\n")) print(write_bytes("/dev/stdout", [116, 104, 105, 114, 100, 10])) print("fourth") }\n' > /tmp/ache-alias-out.ache
./seed/ache emit-c /tmp/ache-alias-out.ache > /tmp/ache-alias-out.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-alias-out /tmp/ache-alias-out.c
/tmp/ache-alias-out > /tmp/ache-alias-out.txt 2> /tmp/ache-alias-err.txt
[ "$(cat /tmp/ache-alias-out.txt)" = "first
second
1
1
third
1
fourth" ] || { echo "FAIL write_file /dev/stdout interleave"; cat /tmp/ache-alias-out.txt; exit 1; }
[ "$(cat /tmp/ache-alias-err.txt)" = "to-err" ] || { echo "FAIL append_file /dev/stderr"; exit 1; }
# writing /dev/stderr flushes stdout first (like eprint), so the
# two keep program order when redirected to one file
printf 'fn main() { print("first") print(write_file("/dev/stderr", "second\\n")) print("third") }\n' > /tmp/ache-alias-order.ache
./seed/ache emit-c /tmp/ache-alias-order.ache > /tmp/ache-alias-order.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-alias-order /tmp/ache-alias-order.c
/tmp/ache-alias-order > /tmp/ache-alias-order.txt 2>&1
[ "$(cat /tmp/ache-alias-order.txt)" = "first
second
1
third" ] || { echo "FAIL write_file /dev/stderr order"; cat /tmp/ache-alias-order.txt; exit 1; }
printf 'keep-me\n' > /tmp/ache-alias-keep.txt
printf 'fn main() { print(write_file("/dev/stdin", "boom")) print(append_file("/dev/stdin", "boom")) print(write_bytes("/dev/stdin", [66])) }\n' > /tmp/ache-alias-wrong.ache
./seed/ache emit-c /tmp/ache-alias-wrong.ache > /tmp/ache-alias-wrong.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-alias-wrong /tmp/ache-alias-wrong.c
[ "$(/tmp/ache-alias-wrong < /tmp/ache-alias-keep.txt)" = "0
0
0" ] || { echo "FAIL write /dev/stdin refused"; exit 1; }
[ "$(cat /tmp/ache-alias-keep.txt)" = "keep-me" ] || { echo "FAIL write /dev/stdin truncated input"; exit 1; }
printf 'fn main() { print(read_file("/dev/stdout")) }\n' > /tmp/ache-alias-rdout.ache
./seed/ache emit-c /tmp/ache-alias-rdout.ache > /tmp/ache-alias-rdout.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-alias-rdout /tmp/ache-alias-rdout.c
expect_fail 2 "read_file /dev/stdout" /tmp/ache-alias-rdout > /tmp/ache-alias-rdout.txt 2>/dev/null
# On a terminal, Ctrl-D ends one read_line; it must not poison later
# reads (EOF flag cleared). Needs a pty, so drive it with python3
# when available: lengths must come out 4, 0, 4.
if command -v python3 > /dev/null 2>&1; then
printf 'fn main() { print(len(read_line())) print(len(read_line())) print(len(read_line())) }\n' > /tmp/ache-tty.ache
./seed/ache emit-c /tmp/ache-tty.ache > /tmp/ache-tty.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-tty /tmp/ache-tty.c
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
    os.execv("/tmp/ache-tty", ["/tmp/ache-tty"])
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
check_diff /tmp/ache-stdin.ache
emit_diff /tmp/ache-stdin.ache
reject "read_line arity" 'fn main() { print(read_line(1)) }'
check_diff /tmp/ache-reject.ache
reject "read_stdin arity" 'fn main() { print(read_stdin("x")) }'
check_diff /tmp/ache-reject.ache
reject "read_line redefinition" 'fn read_line() -> string { return "" } fn main() { print(read_line()) }'
check_diff /tmp/ache-reject.ache
# list_dir: names sorted bytewise, dotfiles in, "." and ".." out,
# empty directory is an empty array, a missing one traps.
rm -rf /tmp/ache-dirtest && mkdir -p /tmp/ache-dirtest/sub
touch /tmp/ache-dirtest/b.txt /tmp/ache-dirtest/a.txt /tmp/ache-dirtest/.hidden
printf 'fn main() { print(join(list_dir("/tmp/ache-dirtest"), ",")) print(len(list_dir("/tmp/ache-dirtest/sub"))) }\n' > /tmp/ache-listdir.ache
./seed/ache emit-c /tmp/ache-listdir.ache > /tmp/ache-listdir.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-listdir /tmp/ache-listdir.c
[ "$(/tmp/ache-listdir)" = ".hidden,a.txt,b.txt,sub
0" ] || { echo "FAIL list_dir"; exit 1; }
printf 'fn main() { print(len(list_dir("/tmp/ache-no-such-dir-xyz"))) }\n' > /tmp/ache-listdir.ache
./seed/ache emit-c /tmp/ache-listdir.ache > /tmp/ache-listdir.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-listdir /tmp/ache-listdir.c
rc=0; err=$(/tmp/ache-listdir 2>&1 >/dev/null) || rc=$?
[ $rc -eq 2 ] && [ "$err" = "cannot open directory /tmp/ache-no-such-dir-xyz" ] || { echo "FAIL list_dir missing rc=$rc err=$err"; exit 1; }
printf 'fn main() { print(join(list_dir("/tmp/ache-dirtest"), ",")) }\n' > /tmp/ache-listdir.ache
check_diff /tmp/ache-listdir.ache
emit_diff /tmp/ache-listdir.ache
reject "list_dir arity" 'fn main() { print(len(list_dir())) }'
check_diff /tmp/ache-reject.ache
reject "list_dir type" 'fn main() { print(len(list_dir(1))) }'
check_diff /tmp/ache-reject.ache
reject "list_dir redefinition" 'fn list_dir(p: string) -> int { return 0 } fn main() { print(1) }'
check_diff /tmp/ache-reject.ache
# path_join/path_dir/path_base: pure '/' string ops, no "." or ".."
# normalization, join is not a sandbox (absolute second arg wins).
printf 'fn main() { print("[" + path_join("a", "b") + "]") print("[" + path_join("a//", "b") + "]") print("[" + path_join("/", "b") + "]") print("[" + path_join("a", "/b") + "]") print("[" + path_join("", "b") + "]") print("[" + path_join("a", "") + "]") print("[" + path_join("", "") + "]") print("[" + path_dir("a/b.txt") + "]") print("[" + path_dir("b.txt") + "]") print("[" + path_dir("/b.txt") + "]") print("[" + path_dir("a/b/") + "]") print("[" + path_dir("a//b") + "]") print("[" + path_dir("/") + "]") print("[" + path_dir("") + "]") print("[" + path_base("a/b.txt") + "]") print("[" + path_base("a/b/") + "]") print("[" + path_base("/") + "]") print("[" + path_base("") + "]") }\n' > /tmp/ache-path.ache
./seed/ache emit-c /tmp/ache-path.ache > /tmp/ache-path.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-path /tmp/ache-path.c
[ "$(/tmp/ache-path)" = "[a/b]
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
check_diff /tmp/ache-path.ache
emit_diff /tmp/ache-path.ache
reject "path_join arity" 'fn main() { print(path_join("a")) }'
check_diff /tmp/ache-reject.ache
reject "path_dir type" 'fn main() { print(path_dir(1)) }'
check_diff /tmp/ache-reject.ache
reject "path_base redefinition" 'fn path_base(p: string) -> string { return p } fn main() { print(1) }'
check_diff /tmp/ache-reject.ache
# path_ext keeps the dot; leading dots of the base are not an
# extension and a dot in a directory part does not count.
printf 'fn main() { print("[" + path_ext("a/b.tar.gz") + "]") print("[" + path_stem("a/b.tar.gz") + "]") print("[" + path_ext(".gitignore") + "]") print("[" + path_stem(".gitignore") + "]") print("[" + path_ext("a/.hidden.txt") + "]") print("[" + path_stem("a/.hidden.txt") + "]") print("[" + path_ext("b.") + "]") print("[" + path_stem("b.") + "]") print("[" + path_ext("a.b/c") + "]") print("[" + path_ext("..") + "]") print("[" + path_stem("..") + "]") print("[" + path_ext("/") + "]") print("[" + path_stem("a/b/") + "]") }\n' > /tmp/ache-ext.ache
./seed/ache emit-c /tmp/ache-ext.ache > /tmp/ache-ext.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-ext /tmp/ache-ext.c
[ "$(/tmp/ache-ext)" = "[.gz]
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
check_diff /tmp/ache-ext.ache
emit_diff /tmp/ache-ext.ache
reject "path_ext arity" 'fn main() { print(path_ext("a", "b")) }'
check_diff /tmp/ache-reject.ache
reject "path_stem type" 'fn main() { print(path_stem(1)) }'
check_diff /tmp/ache-reject.ache
reject "path_ext redefinition" 'fn path_ext(p: string) -> string { return p } fn main() { print(1) }'
check_diff /tmp/ache-reject.ache
# to_bytes/from_bytes: string <-> byte array roundtrip, empty string,
# high bytes, and a pushed byte; from_bytes traps on 0 (a string
# cannot hold NUL, like chr) and on values outside 1..255.
printf 'fn main() { let bs = to_bytes("Hi") print(len(bs)) print(bs[0]) print(bs[1]) print(from_bytes(bs)) print(len(to_bytes(""))) print("[" + from_bytes([]) + "]") let hi = to_bytes(chr(200) + chr(255)) print(hi[0]) print(hi[1]) print(len(from_bytes(hi))) let mut grown = to_bytes("A") push(grown, 66) print(from_bytes(grown)) }\n' > /tmp/ache-tobytes.ache
./seed/ache emit-c /tmp/ache-tobytes.ache > /tmp/ache-tobytes.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-tobytes /tmp/ache-tobytes.c
[ "$(/tmp/ache-tobytes)" = "2
72
105
Hi
0
[]
200
255
2
AB" ] || { echo "FAIL to_bytes/from_bytes"; exit 1; }
check_diff /tmp/ache-tobytes.ache
emit_diff /tmp/ache-tobytes.ache
for bad in 'fn main() { print(from_bytes([65, 0, 66])) }' 'fn main() { print(from_bytes([256])) }' 'fn main() { print(from_bytes([-1])) }'; do
    printf '%s\n' "$bad" > /tmp/ache-tobytesbad.ache
    ./seed/ache emit-c /tmp/ache-tobytesbad.ache > /tmp/ache-tobytesbad.c
    cc -O2 -Wall -Wextra -Werror -o /tmp/ache-tobytesbad /tmp/ache-tobytesbad.c
    expect_fail 1 "from_bytes trap: $bad" /tmp/ache-tobytesbad 2>/dev/null
done
reject "to_bytes arity" 'fn main() { print(len(to_bytes("a", "b"))) }'
check_diff /tmp/ache-reject.ache
reject "from_bytes type" 'fn main() { print(from_bytes("ab")) }'
check_diff /tmp/ache-reject.ache
reject "to_bytes redefinition" 'fn to_bytes(s: string) -> int { return 1 } fn main() { print(1) }'
check_diff /tmp/ache-reject.ache
# file_exists/is_dir: stat-based probes, false (never a trap) for a
# missing path; a directory exists and is_dir, a file exists only.
mkdir -p /tmp/ache-probe-dir
printf 'x' > /tmp/ache-probe-dir/f.txt
printf 'fn main() { print(file_exists("/tmp/ache-probe-dir/f.txt")) print(is_dir("/tmp/ache-probe-dir/f.txt")) print(file_exists("/tmp/ache-probe-dir")) print(is_dir("/tmp/ache-probe-dir")) print(file_exists("/tmp/ache-no-such-path-xyz")) print(is_dir("/tmp/ache-no-such-path-xyz")) print(file_exists("")) }\n' > /tmp/ache-probe.ache
./seed/ache emit-c /tmp/ache-probe.ache > /tmp/ache-probe.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-probe /tmp/ache-probe.c
[ "$(/tmp/ache-probe)" = "1
0
1
1
0
0
0" ] || { echo "FAIL file_exists/is_dir"; exit 1; }
check_diff /tmp/ache-probe.ache
emit_diff /tmp/ache-probe.ache
reject "is_dir type" 'fn main() { print(is_dir(1)) }'
check_diff /tmp/ache-reject.ache
reject "file_exists redefinition" 'fn file_exists(p: string) -> bool { return true } fn main() { print(1) }'
check_diff /tmp/ache-reject.ache
# is_file: regular files only; a directory, a fifo, a missing path,
# and a broken symlink are false, a symlink to a file is true.
rm -rf /tmp/ache-isfile
mkdir -p /tmp/ache-isfile
printf 'x' > /tmp/ache-isfile/f.txt
mkfifo /tmp/ache-isfile/pipe
ln -s /tmp/ache-isfile/f.txt /tmp/ache-isfile/link
ln -s /tmp/ache-isfile/gone.txt /tmp/ache-isfile/broken
printf 'fn main() { print(is_file("/tmp/ache-isfile/f.txt")) print(is_file("/tmp/ache-isfile")) print(is_file("/tmp/ache-isfile/pipe")) print(is_file("/tmp/ache-isfile/link")) print(is_file("/tmp/ache-isfile/broken")) print(is_file("/tmp/ache-no-such-path-xyz")) print(is_file("")) }\n' > /tmp/ache-isfile.ache
./seed/ache emit-c /tmp/ache-isfile.ache > /tmp/ache-isfile.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-isfile-bin /tmp/ache-isfile.c
[ "$(/tmp/ache-isfile-bin)" = "1
0
0
1
0
0
0" ] || { echo "FAIL is_file"; exit 1; }
check_diff /tmp/ache-isfile.ache
emit_diff /tmp/ache-isfile.ache
reject "is_file type" 'fn main() { print(is_file(1)) }'
check_diff /tmp/ache-reject.ache
reject "is_file redefinition" 'fn is_file(p: string) -> bool { return true } fn main() { print(1) }'
check_diff /tmp/ache-reject.ache
# file_size: byte size of a regular file (empty file is 0, symlink
# follows to the target size); -1, never a trap, for a directory, a
# fifo, a broken symlink, a missing path, and the empty path.
printf 'hello' > /tmp/ache-isfile/five.txt
: > /tmp/ache-isfile/empty.txt
printf 'fn main() { print(file_size("/tmp/ache-isfile/five.txt")) print(file_size("/tmp/ache-isfile/empty.txt")) print(file_size("/tmp/ache-isfile/link")) print(file_size("/tmp/ache-isfile")) print(file_size("/tmp/ache-isfile/pipe")) print(file_size("/tmp/ache-isfile/broken")) print(file_size("/tmp/ache-no-such-path-xyz")) print(file_size("")) }\n' > /tmp/ache-fsize.ache
./seed/ache emit-c /tmp/ache-fsize.ache > /tmp/ache-fsize.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-fsize-bin /tmp/ache-fsize.c
[ "$(/tmp/ache-fsize-bin)" = "5
0
1
-1
-1
-1
-1
-1" ] || { echo "FAIL file_size"; exit 1; }
check_diff /tmp/ache-fsize.ache
emit_diff /tmp/ache-fsize.ache
reject "file_size type" 'fn main() { print(file_size(1)) }'
check_diff /tmp/ache-reject.ache
reject "file_size redefinition" 'fn file_size(p: string) -> int { return 1 } fn main() { print(1) }'
check_diff /tmp/ache-reject.ache
# A local binding may not shadow a builtin name (let, parameter, for
# variable, match bind): a call to that name always dispatches to the
# builtin, so the binding would silently not be what is called. The
# same rule globals and functions already had.
reject "let shadows builtin" 'fn main() { let mkdir = 1 print(mkdir) }'
check_diff /tmp/ache-reject.ache
reject "param shadows builtin" 'fn f(len: int) -> int { return len } fn main() { print(f(3)) }'
check_diff /tmp/ache-reject.ache
reject "for shadows builtin" 'fn main() { for print in 0..2 { print(print) } }'
check_diff /tmp/ache-reject.ache
reject "match bind shadows builtin" 'enum E { A(int), B } fn main() { let e = E.A(1) print(match e { E.A(str) => str, E.B => 0 }) }'
check_diff /tmp/ache-reject.ache
# A struct is constructed by calling its name, so a struct named like
# a builtin could never be constructed; an enum is constructed
# through field access, so an enum name may be a builtin.
reject "struct shadows builtin" 'struct len { x: int } fn main() { print(1) }'
check_diff /tmp/ache-reject.ache
# A primitive type name always means the primitive in an annotation,
# so no struct or enum may take one either.
reject "struct named int" 'struct int { x: int } fn main() { print(1) }'
check_diff /tmp/ache-reject.ache
reject "enum named string" 'enum string { A } fn main() { print(1) }'
check_diff /tmp/ache-reject.ache
reject "struct named bool" 'struct bool { x: int } fn main() { print(1) }'
check_diff /tmp/ache-reject.ache
reject "enum named float" 'enum float { A B } fn main() { print(1) }'
check_diff /tmp/ache-reject.ache
printf 'enum len { A(int), B } fn main() { let e = len.A(7) print(match e { len.A(v) => v, len.B => 0 }) print(len("abc")) }\n' > /tmp/ache-enum-builtin.ache
check_diff /tmp/ache-enum-builtin.ache
emit_diff /tmp/ache-enum-builtin.ache
./seed/ache emit-c /tmp/ache-enum-builtin.ache > /tmp/ache-enum-builtin.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-enum-builtin /tmp/ache-enum-builtin.c
[ "$(/tmp/ache-enum-builtin)" = "7
3" ] || { echo "FAIL enum named like a builtin"; exit 1; }
# mkdir/remove_file: single level, false (never a trap) when the
# directory exists, the parent is missing, the path is missing, or
# remove_file is aimed at a directory; a symlink is unlinked itself,
# its target stays.
rm -rf /tmp/ache-fsops /tmp/ache-fsops-link
printf 'keep' > /tmp/ache-fsops-target.txt
ln -s /tmp/ache-fsops-target.txt /tmp/ache-fsops-link
printf 'fn main() { print(mkdir("/tmp/ache-fsops")) print(mkdir("/tmp/ache-fsops")) print(mkdir("/tmp/ache-fsops/a/b")) print(is_dir("/tmp/ache-fsops")) print(write_file("/tmp/ache-fsops/f.txt", "x")) print(remove_file("/tmp/ache-fsops")) print(remove_file("/tmp/ache-fsops/f.txt")) print(remove_file("/tmp/ache-fsops/f.txt")) print(remove_file("/tmp/ache-fsops-link")) print(read_file("/tmp/ache-fsops-target.txt")) print(mkdir("")) print(remove_file("")) }\n' > /tmp/ache-fsops.ache
./seed/ache emit-c /tmp/ache-fsops.ache > /tmp/ache-fsops.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-fsops-bin /tmp/ache-fsops.c
[ "$(/tmp/ache-fsops-bin)" = "1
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
[ -d /tmp/ache-fsops ] && [ ! -e /tmp/ache-fsops-link ] || { echo "FAIL mkdir/remove_file state"; exit 1; }
check_diff /tmp/ache-fsops.ache
emit_diff /tmp/ache-fsops.ache
reject "mkdir type" 'fn main() { print(mkdir(1)) }'
check_diff /tmp/ache-reject.ache
reject "remove_file redefinition" 'fn remove_file(p: string) -> bool { return true } fn main() { print(1) }'
check_diff /tmp/ache-reject.ache
# rename_file: moves a file, atomically replaces an existing
# destination file, refuses a directory source or destination, and
# moves a symlink itself (even a broken one) without following it.
# Missing source and empty paths are false, never a trap.
rm -rf /tmp/ache-rename /tmp/ache-rename-link /tmp/ache-rename-broken
mkdir -p /tmp/ache-rename/sub
printf 'old' > /tmp/ache-rename/a.txt
printf 'victim' > /tmp/ache-rename/b.txt
ln -s /tmp/ache-rename/b.txt /tmp/ache-rename-link
ln -s /tmp/ache-rename/no-such-target /tmp/ache-rename-broken
printf 'fn main() { print(rename_file("/tmp/ache-rename/a.txt", "/tmp/ache-rename/b.txt")) print(read_file("/tmp/ache-rename/b.txt")) print(file_exists("/tmp/ache-rename/a.txt")) print(rename_file("/tmp/ache-rename/sub", "/tmp/ache-rename/sub2")) print(is_dir("/tmp/ache-rename/sub")) print(rename_file("/tmp/ache-rename/b.txt", "/tmp/ache-rename/sub")) print(rename_file("/tmp/ache-rename-link", "/tmp/ache-rename/link2")) print(read_file("/tmp/ache-rename/link2")) print(rename_file("/tmp/ache-rename-broken", "/tmp/ache-rename/broken2")) print(remove_file("/tmp/ache-rename/broken2")) print(rename_file("/tmp/ache-rename/missing.txt", "/tmp/ache-rename/c.txt")) print(rename_file("", "/tmp/ache-rename/c.txt")) print(rename_file("/tmp/ache-rename/b.txt", "")) }\n' > /tmp/ache-rename.ache
./seed/ache emit-c /tmp/ache-rename.ache > /tmp/ache-rename.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-rename-bin /tmp/ache-rename.c
[ "$(/tmp/ache-rename-bin)" = "1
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
[ -L /tmp/ache-rename/link2 ] && [ ! -e /tmp/ache-rename-link ] || { echo "FAIL rename_file symlink state"; exit 1; }
check_diff /tmp/ache-rename.ache
emit_diff /tmp/ache-rename.ache
reject "rename_file type" 'fn main() { print(rename_file("a", 1)) }'
check_diff /tmp/ache-reject.ache
reject "rename_file arity" 'fn main() { print(rename_file("a")) }'
check_diff /tmp/ache-reject.ache
reject "rename_file redefinition" 'fn rename_file(a: string, b: string) -> bool { return true } fn main() { print(1) }'
check_diff /tmp/ache-reject.ache
# now_ms is wall-clock epoch ms; monotonic_ms never goes backwards;
# sleep_ms waits at least roughly the requested time (lower bound
# only, scheduling may overshoot) and traps on a negative duration.
printf 'fn main() { print(now_ms() > 1700000000000) let a = monotonic_ms() sleep_ms(20) let b = monotonic_ms() print(b >= a) print(b - a >= 10) }\n' > /tmp/ache-time.ache
./seed/ache emit-c /tmp/ache-time.ache > /tmp/ache-time.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-time /tmp/ache-time.c
[ "$(/tmp/ache-time)" = "1
1
1" ] || { echo "FAIL time builtins"; exit 1; }
check_diff /tmp/ache-time.ache
emit_diff /tmp/ache-time.ache
printf 'fn main() { sleep_ms(-1) }\n' > /tmp/ache-sleepneg.ache
./seed/ache emit-c /tmp/ache-sleepneg.ache > /tmp/ache-sleepneg.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-sleepneg /tmp/ache-sleepneg.c
rc=0; /tmp/ache-sleepneg > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL sleep_ms negative rc=$rc"; exit 1; }
reject "now_ms arity" 'fn main() { print(now_ms(1)) }'
check_diff /tmp/ache-reject.ache
reject "sleep_ms type" 'fn main() { sleep_ms("x") }'
check_diff /tmp/ache-reject.ache
reject "sleep_ms is void" 'fn main() { print(sleep_ms(0)) }'
check_diff /tmp/ache-reject.ache
reject "monotonic_ms redefinition" 'fn monotonic_ms() -> int { return 0 } fn main() { }'
check_diff /tmp/ache-reject.ache
# abs/min/max are polymorphic over int and float: the result type is
# the argument type, float NaN propagates, abs(INT64_MIN) traps
# instead of wrapping, and abs(-0.0) is +0.0.
printf 'fn main() { print(abs(-7)) print(abs(7)) print(abs(-2.5)) print(abs(-0.0)) print(min(3, 9)) print(max(3, 9)) print(min(2.5, 1.5)) print(max(2.5, 1.5)) let nan = 0.0 / 0.0 print(min(nan, 1.0) != min(nan, 1.0)) print(max(1.0, nan) != max(1.0, nan)) print(abs(nan) != abs(nan)) }\n' > /tmp/ache-absminmax.ache
./seed/ache emit-c /tmp/ache-absminmax.ache > /tmp/ache-absminmax.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-absminmax /tmp/ache-absminmax.c
[ "$(/tmp/ache-absminmax)" = "7
7
2.5
0
3
9
1.5
2.5
1
1
1" ] || { echo "FAIL abs/min/max"; /tmp/ache-absminmax; exit 1; }
check_diff /tmp/ache-absminmax.ache
emit_diff /tmp/ache-absminmax.ache
# float min/max keep the signed zero: -0.0 is the minimum and 0.0
# the maximum of the two zeros, in either argument order
printf 'fn main() { print(str_float(min(-0.0, 0.0))) print(str_float(min(0.0, -0.0))) print(str_float(max(-0.0, 0.0))) print(str_float(max(0.0, -0.0))) print(str_float(min(-0.0, -0.0))) print(str_float(max(0.0, 0.0))) }\n' > /tmp/ache-minmaxzero.ache
./seed/ache emit-c /tmp/ache-minmaxzero.ache > /tmp/ache-minmaxzero.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-minmaxzero /tmp/ache-minmaxzero.c
[ "$(/tmp/ache-minmaxzero)" = "-0.0
-0.0
0.0
0.0
-0.0
0.0" ] || { echo "FAIL min/max signed zero"; /tmp/ache-minmaxzero; exit 1; }
check_diff /tmp/ache-minmaxzero.ache
emit_diff /tmp/ache-minmaxzero.ache
printf 'fn main() { print(abs(-9223372036854775807 - 1)) }\n' > /tmp/ache-absmin.ache
./seed/ache emit-c /tmp/ache-absmin.ache > /tmp/ache-absmin.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-absmin /tmp/ache-absmin.c
rc=0; /tmp/ache-absmin > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL abs INT64_MIN rc=$rc"; exit 1; }
reject "abs string" 'fn main() { print(abs("x")) }'
check_diff /tmp/ache-reject.ache
reject "abs arity" 'fn main() { print(abs(1, 2)) }'
check_diff /tmp/ache-reject.ache
reject "min mixed types" 'fn main() { print(min(1, 2.0)) }'
check_diff /tmp/ache-reject.ache
reject "max string" 'fn main() { print(max("a", "b")) }'
check_diff /tmp/ache-reject.ache
reject "abs redefinition" 'fn abs(x: int) -> int { return x } fn main() { }'
check_diff /tmp/ache-reject.ache
# sort_strings sorts a string array in place in byte order;
# reverse reverses either array kind in place. Both need a mutable
# place, like sort.
printf 'fn main() { let mut ws = ["pear", "Apple", "apple", "pear", ""] sort_strings(ws) print(join(ws, "|")) let mut one = ["x"] sort_strings(one) print(join(one, "|")) let mut xs = [1, 2, 3, 4] reverse(xs) print(xs[0]) print(xs[3]) let mut ys = [1, 2, 3] reverse(ys) print(ys[0]) print(ys[1]) print(ys[2]) reverse(ws) print(join(ws, "|")) }\n' > /tmp/ache-sortrev.ache
./seed/ache emit-c /tmp/ache-sortrev.ache > /tmp/ache-sortrev.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-sortrev /tmp/ache-sortrev.c
[ "$(/tmp/ache-sortrev)" = "|Apple|apple|pear|pear
x
4
1
3
2
1
pear|pear|apple|Apple|" ] || { echo "FAIL sort_strings/reverse"; /tmp/ache-sortrev; exit 1; }
check_diff /tmp/ache-sortrev.ache
emit_diff /tmp/ache-sortrev.ache
reject "sort_strings int array" 'fn main() { let mut xs = [2, 1] sort_strings(xs) }'
check_diff /tmp/ache-reject.ache
reject "sort_strings immutable" 'fn main() { let ws = ["b", "a"] sort_strings(ws) }'
check_diff /tmp/ache-reject.ache
reject "reverse immutable" 'fn main() { let xs = [1, 2] reverse(xs) }'
check_diff /tmp/ache-reject.ache
reject "reverse string" 'fn main() { let mut s = "ab" reverse(s) }'
check_diff /tmp/ache-reject.ache
reject "reverse is void" 'fn main() { let mut xs = [1] print(reverse(xs)) }'
check_diff /tmp/ache-reject.ache
reject "sort_strings redefinition" 'fn sort_strings(xs: int) { } fn main() { }'
check_diff /tmp/ache-reject.ache
# pop removes and returns the last element of either array kind;
# the element type follows the array, and an empty array traps
# like an out-of-bounds index. It needs a mutable place, like push.
printf 'fn main() { let mut xs = [1, 2, 3] print(pop(xs)) print(len(xs)) print(pop(xs) + pop(xs)) push(xs, 9) print(pop(xs)) let mut ws = ["a", "b"] print(pop(ws)) print(join(ws, "|")) let mut one = [7] print(pop(one)) print(len(one)) }\n' > /tmp/ache-pop.ache
./seed/ache emit-c /tmp/ache-pop.ache > /tmp/ache-pop.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-pop /tmp/ache-pop.c
[ "$(/tmp/ache-pop)" = "3
2
3
9
b
a
7
0" ] || { echo "FAIL pop"; /tmp/ache-pop; exit 1; }
check_diff /tmp/ache-pop.ache
emit_diff /tmp/ache-pop.ache
printf 'fn main() { let mut xs = [1] print(pop(xs)) print(pop(xs)) }\n' > /tmp/ache-pop-empty.ache
./seed/ache emit-c /tmp/ache-pop-empty.ache > /tmp/ache-pop-empty.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-pop-empty /tmp/ache-pop-empty.c
if /tmp/ache-pop-empty > /dev/null 2> /tmp/ache-pop-empty.err; then echo "FAIL pop empty ran"; exit 1; fi
grep -q "pop from empty array" /tmp/ache-pop-empty.err || { echo "FAIL pop empty message"; exit 1; }
emit_diff /tmp/ache-pop-empty.ache
reject "pop immutable" 'fn main() { let xs = [1, 2] print(pop(xs)) }'
check_diff /tmp/ache-reject.ache
reject "pop string" 'fn main() { let mut s = "ab" print(pop(s)) }'
check_diff /tmp/ache-reject.ache
reject "pop arity" 'fn main() { let mut xs = [1] print(pop(xs, xs)) }'
check_diff /tmp/ache-reject.ache
reject "pop redefinition" 'fn pop(xs: int) -> int { return xs } fn main() { }'
check_diff /tmp/ache-reject.ache
# remove_at removes and returns element i of either array kind,
# shifting the tail left; the element type follows the array and
# an out-of-bounds index traps like a plain index. Mutable only.
printf 'fn main() { let mut xs = [10, 20, 30, 40] print(remove_at(xs, 1)) print(len(xs)) print(xs[0] + xs[1] + xs[2]) print(remove_at(xs, 0)) print(remove_at(xs, len(xs) - 1)) print(len(xs)) let mut ws = ["a", "b", "c"] print(remove_at(ws, 2)) print(join(ws, "|")) let mut ys = [1, 2, 3] print(remove_at(ys, pop(ys) - 3)) print(len(ys)) }\n' > /tmp/ache-remove-at.ache
./seed/ache emit-c /tmp/ache-remove-at.ache > /tmp/ache-remove-at.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-remove-at /tmp/ache-remove-at.c
[ "$(/tmp/ache-remove-at)" = "20
3
80
10
40
1
c
a|b
1
1" ] || { echo "FAIL remove_at"; /tmp/ache-remove-at; exit 1; }
check_diff /tmp/ache-remove-at.ache
emit_diff /tmp/ache-remove-at.ache
printf 'fn main() { let mut xs = [1, 2] print(remove_at(xs, 2)) }\n' > /tmp/ache-remove-at-oob.ache
./seed/ache emit-c /tmp/ache-remove-at-oob.ache > /tmp/ache-remove-at-oob.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-remove-at-oob /tmp/ache-remove-at-oob.c
if /tmp/ache-remove-at-oob > /dev/null 2> /tmp/ache-remove-at-oob.err; then echo "FAIL remove_at oob ran"; exit 1; fi
grep -q "index out of bounds: 2 (len 2)" /tmp/ache-remove-at-oob.err || { echo "FAIL remove_at oob message"; exit 1; }
emit_diff /tmp/ache-remove-at-oob.ache
printf 'fn main() { let mut xs = [1, 2] print(remove_at(xs, 0 - 1)) }\n' > /tmp/ache-remove-at-neg.ache
./seed/ache emit-c /tmp/ache-remove-at-neg.ache > /tmp/ache-remove-at-neg.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-remove-at-neg /tmp/ache-remove-at-neg.c
if /tmp/ache-remove-at-neg > /dev/null 2>&1; then echo "FAIL remove_at negative ran"; exit 1; fi
emit_diff /tmp/ache-remove-at-neg.ache
reject "remove_at immutable" 'fn main() { let xs = [1, 2] print(remove_at(xs, 0)) }'
check_diff /tmp/ache-reject.ache
reject "remove_at string" 'fn main() { let mut s = "ab" print(remove_at(s, 0)) }'
check_diff /tmp/ache-reject.ache
reject "remove_at index type" 'fn main() { let mut xs = [1] print(remove_at(xs, "0")) }'
check_diff /tmp/ache-reject.ache
reject "remove_at arity" 'fn main() { let mut xs = [1] print(remove_at(xs)) }'
check_diff /tmp/ache-reject.ache
reject "remove_at redefinition" 'fn remove_at(xs: int, i: int) -> int { return i } fn main() { }'
check_diff /tmp/ache-reject.ache
# insert puts a value at index i (0..len) in either array kind,
# shifting the tail right and growing past capacity; i == len
# appends and anything past it traps. Mutable place, like push.
printf 'fn main() { let mut xs = [10, 30] insert(xs, 1, 20) insert(xs, 0, 0) insert(xs, len(xs), 40) print(len(xs)) print(xs[0] + xs[1] + xs[2] + xs[3] + xs[4]) let mut ys = [1] let mut i = 0 while i < 20 { insert(ys, 0, i) i = i + 1 } print(len(ys)) print(ys[0]) print(ys[20]) let mut ws = ["a", "c"] insert(ws, 1, "b") print(join(ws, "|")) let mut zs = [5, 6, 7] insert(zs, 1, pop(zs)) print(zs[0] + zs[1] + zs[2]) print(len(zs)) }\n' > /tmp/ache-insert.ache
./seed/ache emit-c /tmp/ache-insert.ache > /tmp/ache-insert.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-insert /tmp/ache-insert.c
[ "$(/tmp/ache-insert)" = "5
100
21
19
1
a|b|c
18
3" ] || { echo "FAIL insert"; /tmp/ache-insert; exit 1; }
check_diff /tmp/ache-insert.ache
emit_diff /tmp/ache-insert.ache
printf 'fn main() { let mut xs = [1, 2] insert(xs, 3, 9) }\n' > /tmp/ache-insert-oob.ache
./seed/ache emit-c /tmp/ache-insert-oob.ache > /tmp/ache-insert-oob.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-insert-oob /tmp/ache-insert-oob.c
if /tmp/ache-insert-oob > /dev/null 2> /tmp/ache-insert-oob.err; then echo "FAIL insert oob ran"; exit 1; fi
grep -q "index out of bounds: 3 (len 2)" /tmp/ache-insert-oob.err || { echo "FAIL insert oob message"; exit 1; }
emit_diff /tmp/ache-insert-oob.ache
printf 'fn main() { let mut xs = [1, 2] insert(xs, 0 - 1, 9) }\n' > /tmp/ache-insert-neg.ache
./seed/ache emit-c /tmp/ache-insert-neg.ache > /tmp/ache-insert-neg.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-insert-neg /tmp/ache-insert-neg.c
if /tmp/ache-insert-neg > /dev/null 2>&1; then echo "FAIL insert negative ran"; exit 1; fi
emit_diff /tmp/ache-insert-neg.ache
# A huge constant index must still compile -Werror clean and trap
# at run time, not fail the C compile (gcc alloc-size analysis).
printf 'fn main() { let mut xs = [1] insert(xs, 9223372036854775807, 9) }\n' > /tmp/ache-insert-huge.ache
./seed/ache emit-c /tmp/ache-insert-huge.ache > /tmp/ache-insert-huge.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-insert-huge /tmp/ache-insert-huge.c
if /tmp/ache-insert-huge > /dev/null 2> /tmp/ache-insert-huge.err; then echo "FAIL insert huge ran"; exit 1; fi
grep -q "index out of bounds: 9223372036854775807 (len 1)" /tmp/ache-insert-huge.err || { echo "FAIL insert huge message"; exit 1; }
emit_diff /tmp/ache-insert-huge.ache
reject "insert immutable" 'fn main() { let xs = [1, 2] insert(xs, 0, 9) }'
check_diff /tmp/ache-reject.ache
reject "insert string" 'fn main() { let mut s = "ab" insert(s, 0, 9) }'
check_diff /tmp/ache-reject.ache
reject "insert index type" 'fn main() { let mut xs = [1] insert(xs, "0", 9) }'
check_diff /tmp/ache-reject.ache
reject "insert value type" 'fn main() { let mut xs = [1] insert(xs, 0, "9") }'
check_diff /tmp/ache-reject.ache
reject "insert string value type" 'fn main() { let mut ws = ["a"] insert(ws, 0, 9) }'
check_diff /tmp/ache-reject.ache
reject "insert arity" 'fn main() { let mut xs = [1] insert(xs, 0) }'
check_diff /tmp/ache-reject.ache
reject "insert is void" 'fn main() { let mut xs = [1] print(insert(xs, 0, 9)) }'
check_diff /tmp/ache-reject.ache
reject "insert redefinition" 'fn insert(xs: int, i: int, v: int) { } fn main() { }'
check_diff /tmp/ache-reject.ache
# clear empties either array kind but keeps it usable; the
# capacity stays, so refilling a reused buffer does not regrow.
printf 'fn main() { let mut xs = [1, 2, 3] clear(xs) print(len(xs)) push(xs, 9) print(xs[0]) clear(xs) clear(xs) print(len(xs)) let mut ws = ["a", "b"] clear(ws) print(len(ws)) push(ws, "z") print(join(ws, "|")) }\n' > /tmp/ache-clear.ache
./seed/ache emit-c /tmp/ache-clear.ache > /tmp/ache-clear.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-clear /tmp/ache-clear.c
[ "$(/tmp/ache-clear)" = "0
9
0
0
z" ] || { echo "FAIL clear"; /tmp/ache-clear; exit 1; }
check_diff /tmp/ache-clear.ache
emit_diff /tmp/ache-clear.ache
reject "clear immutable" 'fn main() { let xs = [1, 2] clear(xs) }'
check_diff /tmp/ache-reject.ache
reject "clear string" 'fn main() { let mut s = "ab" clear(s) }'
check_diff /tmp/ache-reject.ache
reject "clear arity" 'fn main() { let mut xs = [1] clear(xs, xs) }'
check_diff /tmp/ache-reject.ache
reject "clear is void" 'fn main() { let mut xs = [1] print(clear(xs)) }'
check_diff /tmp/ache-reject.ache
reject "clear redefinition" 'fn clear(xs: int) { } fn main() { }'
check_diff /tmp/ache-reject.ache
# truncate drops the tail past n in either array kind, keeping
# the array usable; n outside 0..len traps. Mutable place.
printf 'fn main() { let mut xs = [1, 2, 3, 4] truncate(xs, 2) print(len(xs)) print(xs[0] + xs[1]) truncate(xs, 2) print(len(xs)) push(xs, 9) print(xs[2]) truncate(xs, 0) print(len(xs)) let mut ws = ["a", "b", "c"] truncate(ws, 1) print(join(ws, "|")) let mut zs = [5, 6, 7] truncate(zs, pop(zs) - 5) print(len(zs)) print(zs[0] + zs[1]) }\n' > /tmp/ache-truncate.ache
./seed/ache emit-c /tmp/ache-truncate.ache > /tmp/ache-truncate.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-truncate /tmp/ache-truncate.c
[ "$(/tmp/ache-truncate)" = "2
3
2
9
0
a
2
11" ] || { echo "FAIL truncate"; /tmp/ache-truncate; exit 1; }
check_diff /tmp/ache-truncate.ache
emit_diff /tmp/ache-truncate.ache
printf 'fn main() { let mut xs = [1, 2] truncate(xs, 3) }\n' > /tmp/ache-truncate-oob.ache
./seed/ache emit-c /tmp/ache-truncate-oob.ache > /tmp/ache-truncate-oob.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-truncate-oob /tmp/ache-truncate-oob.c
if /tmp/ache-truncate-oob > /dev/null 2> /tmp/ache-truncate-oob.err; then echo "FAIL truncate oob ran"; exit 1; fi
grep -q "truncate out of bounds: 3 (len 2)" /tmp/ache-truncate-oob.err || { echo "FAIL truncate oob message"; exit 1; }
emit_diff /tmp/ache-truncate-oob.ache
printf 'fn main() { let mut xs = [1, 2] truncate(xs, 0 - 1) }\n' > /tmp/ache-truncate-neg.ache
./seed/ache emit-c /tmp/ache-truncate-neg.ache > /tmp/ache-truncate-neg.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-truncate-neg /tmp/ache-truncate-neg.c
if /tmp/ache-truncate-neg > /dev/null 2>&1; then echo "FAIL truncate negative ran"; exit 1; fi
emit_diff /tmp/ache-truncate-neg.ache
reject "truncate immutable" 'fn main() { let xs = [1, 2] truncate(xs, 1) }'
check_diff /tmp/ache-reject.ache
reject "truncate string" 'fn main() { let mut s = "ab" truncate(s, 1) }'
check_diff /tmp/ache-reject.ache
reject "truncate length type" 'fn main() { let mut xs = [1] truncate(xs, "1") }'
check_diff /tmp/ache-reject.ache
reject "truncate arity" 'fn main() { let mut xs = [1] truncate(xs) }'
check_diff /tmp/ache-reject.ache
reject "truncate is void" 'fn main() { let mut xs = [1] print(truncate(xs, 0)) }'
check_diff /tmp/ache-reject.ache
reject "truncate redefinition" 'fn truncate(xs: int, n: int) { } fn main() { }'
check_diff /tmp/ache-reject.ache
# swap exchanges two elements of either array kind; either
# index outside 0..len traps and i == j is a no-op. Mutable place.
printf 'fn main() { let mut xs = [10, 20, 30] swap(xs, 0, 2) print(xs[0]) print(xs[2]) swap(xs, 1, 1) print(xs[1]) let mut ws = ["a", "b", "c"] swap(ws, 0, 1) print(join(ws, "|")) let mut zs = [10, 20, 30, 40] swap(zs, 0, pop(zs) - 38) print(zs[0]) print(zs[2]) print(len(zs)) }\n' > /tmp/ache-swap.ache
./seed/ache emit-c /tmp/ache-swap.ache > /tmp/ache-swap.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-swap /tmp/ache-swap.c
[ "$(/tmp/ache-swap)" = "30
10
20
b|a|c
30
10
3" ] || { echo "FAIL swap"; /tmp/ache-swap; exit 1; }
check_diff /tmp/ache-swap.ache
emit_diff /tmp/ache-swap.ache
printf 'fn main() { let mut xs = [1, 2] swap(xs, 0, 2) }\n' > /tmp/ache-swap-oob.ache
./seed/ache emit-c /tmp/ache-swap-oob.ache > /tmp/ache-swap-oob.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-swap-oob /tmp/ache-swap-oob.c
if /tmp/ache-swap-oob > /dev/null 2> /tmp/ache-swap-oob.err; then echo "FAIL swap oob ran"; exit 1; fi
grep -q "index out of bounds: 2 (len 2)" /tmp/ache-swap-oob.err || { echo "FAIL swap oob message"; exit 1; }
emit_diff /tmp/ache-swap-oob.ache
printf 'fn main() { let mut xs = [1, 2] swap(xs, 0 - 1, 1) }\n' > /tmp/ache-swap-neg.ache
./seed/ache emit-c /tmp/ache-swap-neg.ache > /tmp/ache-swap-neg.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-swap-neg /tmp/ache-swap-neg.c
if /tmp/ache-swap-neg > /dev/null 2>&1; then echo "FAIL swap negative ran"; exit 1; fi
emit_diff /tmp/ache-swap-neg.ache
reject "swap immutable" 'fn main() { let xs = [1, 2] swap(xs, 0, 1) }'
check_diff /tmp/ache-reject.ache
reject "swap string" 'fn main() { let mut s = "ab" swap(s, 0, 1) }'
check_diff /tmp/ache-reject.ache
reject "swap index type" 'fn main() { let mut xs = [1] swap(xs, 0, "1") }'
check_diff /tmp/ache-reject.ache
reject "swap arity" 'fn main() { let mut xs = [1] swap(xs, 0) }'
check_diff /tmp/ache-reject.ache
reject "swap is void" 'fn main() { let mut xs = [1] print(swap(xs, 0, 0)) }'
check_diff /tmp/ache-reject.ache
reject "swap redefinition" 'fn swap(xs: int, i: int, j: int) { } fn main() { }'
check_diff /tmp/ache-reject.ache
# top-level symbol lookup is hash-indexed, not a scan per reference:
# 4000 functions called in reverse definition order (the worst case
# for a linear scan) check and emit well inside the timeout, and a
# duplicate hiding at the end is still caught
awk 'BEGIN { for (i = 0; i < 4000; i++) printf "fn f%d(x: int) -> int { return x + %d }\n", i, i;
             print "fn main() {";
             for (i = 3999; i >= 0; i--) printf "print(f%d(1))\n", i;
             print "}" }' > /tmp/ache-manyfns.ache
$TO ./seed/ache check /tmp/ache-manyfns.ache > /dev/null
$TO ./seed/ache emit-c /tmp/ache-manyfns.ache > /dev/null
{ cat /tmp/ache-manyfns.ache; echo 'fn f0(x: int) -> int { return x }'; } > /tmp/ache-manyfns-dup.ache
rc=0; ./seed/ache check /tmp/ache-manyfns-dup.ache > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL duplicate fn among many rc=$rc"; exit 1; }
check_diff /tmp/ache-manyfns.ache
emit_diff /tmp/ache-manyfns.ache
# globals are looked up in the index, not copied into every scope:
# 4000 globals referenced in reverse order stay fast, and a local
# shadowing a global (then the global again after the block) works
awk 'BEGIN { for (i = 0; i < 4000; i++) printf "let g%d = %d\n", i, i;
             print "fn main() {";
             for (i = 3999; i >= 0; i--) printf "print(g%d)\n", i;
             print "}" }' > /tmp/ache-manyglobals.ache
$TO ./seed/ache check /tmp/ache-manyglobals.ache > /dev/null
$TO ./seed/ache emit-c /tmp/ache-manyglobals.ache > /dev/null
check_diff /tmp/ache-manyglobals.ache
emit_diff /tmp/ache-manyglobals.ache
# local lookup is hash-indexed, not a backwards scope scan per
# reference: 20000 locals referenced in declaration order (the
# worst case for a scan, which quadruples per doubling) check and
# emit well inside the timeout
awk 'BEGIN { print "fn main() {";
             for (i = 0; i < 20000; i++) printf "let v%d = %d\n", i, i;
             for (i = 0; i < 20000; i++) printf "print(v%d)\n", i;
             print "}" }' > /tmp/ache-manylocals.ache
$TO ./seed/ache check /tmp/ache-manylocals.ache > /dev/null
$TO ./seed/ache emit-c /tmp/ache-manylocals.ache > /dev/null
check_diff /tmp/ache-manylocals.ache
emit_diff /tmp/ache-manylocals.ache
# duplicate parameters are a hash set, not a rescan of the previous
# parameters per parameter: 20000 parameters stay fast, and a
# duplicate hiding at the end is still caught
awk 'BEGIN { printf "fn f(";
             for (i = 0; i < 20000; i++) printf "%sp%d: int", (i ? ", " : ""), i;
             print ") -> int { return p0 }";
             print "fn main() { print(1) }" }' > /tmp/ache-manyparams.ache
$TO ./seed/ache check /tmp/ache-manyparams.ache > /dev/null
check_diff /tmp/ache-manyparams.ache
awk 'BEGIN { printf "fn f(";
             for (i = 0; i < 20000; i++) printf "%sp%d: int", (i ? ", " : ""), i;
             print ", p0: int) -> int { return p0 }";
             print "fn main() { print(1) }" }' > /tmp/ache-manyparams-dup.ache
rc=0; ./seed/ache check /tmp/ache-manyparams-dup.ache > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL duplicate param among many rc=$rc"; exit 1; }
check_diff /tmp/ache-manyparams-dup.ache
# a match arm spelled with 200k leading zeros must not send the
# self-hosted pattern_key quadratic (chr-by-chr concat retained
# every prefix and never finished); it still duplicates 1
{ printf 'fn main() { print(match 1 { '; head -c 200000 /dev/zero | tr '\0' '0'; printf '1 => 1, _ => 0 }) }\n'; } > /tmp/ache-patzeros.ache
check_diff /tmp/ache-patzeros.ache
emit_diff /tmp/ache-patzeros.ache
{ printf 'fn main() { print(match 1 { '; head -c 200000 /dev/zero | tr '\0' '0'; printf '1 => 1, 1 => 2, _ => 0 }) }\n'; } > /tmp/ache-patzeros-dup.ache
rc=0; ./seed/ache check /tmp/ache-patzeros-dup.ache > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL duplicate leading-zero arm rc=$rc"; exit 1; }
check_diff /tmp/ache-patzeros-dup.ache
# long numeric literals emit in bulk, not chr by chr: 200k float
# zeros and 200k hex leading zeros stay well inside the timeout
{ printf 'fn main() { print(1.'; head -c 200000 /dev/zero | tr '\0' '0'; printf ') }\n'; } > /tmp/ache-floatzeros.ache
emit_diff /tmp/ache-floatzeros.ache
{ printf 'fn main() { print(0x'; head -c 200000 /dev/zero | tr '\0' '0'; printf '1) }\n'; } > /tmp/ache-hexzeros.ache
emit_diff /tmp/ache-hexzeros.ache
printf 'struct P { x: int }\nlet mut counter = 1\nlet p = P(7)\nlet doubled = counter + p.x\nfn bump() -> int { counter += 1 return counter }\nfn main() { print(doubled) print(bump()) let counter = 100 print(counter) if true { let p = P(9) print(p.x) } print(p.x) print(counter) }\n' > /tmp/ache-globalshadow.ache
./seed/ache emit-c /tmp/ache-globalshadow.ache > /tmp/ache-globalshadow.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-globalshadow /tmp/ache-globalshadow.c
[ "$(/tmp/ache-globalshadow)" = "8
2
100
9
7
100" ] || { echo "FAIL global shadowing"; exit 1; }
check_diff /tmp/ache-globalshadow.ache
emit_diff /tmp/ache-globalshadow.ache
# ends_with completes the string predicate trio; an empty suffix
# matches, a longer suffix does not, comparison is case-sensitive.
# replace is non-overlapping left to right; an empty needle is a
# no-op, deleting and growing replacements both work
printf 'fn main() { print(ends_with("hello.ache", ".ache")) print(ends_with("hello", "")) print(ends_with("hi", "hello")) print(ends_with("hello", "hello")) print(ends_with("", "")) print(ends_with("Hello", "hello")) print(replace("aaa", "aa", "b")) print(replace("abc", "", "x")) print(replace("abc", "z", "x")) print(replace("a-b-c", "-", "")) print(replace("aaa", "a", "bb")) print(len(replace("hello world", "o", "0"))) print(replace("abab", "ab", "ba")) }\n' > /tmp/ache-strpred.ache
./seed/ache emit-c /tmp/ache-strpred.ache > /tmp/ache-strpred.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-strpred /tmp/ache-strpred.c
[ "$(/tmp/ache-strpred)" = "1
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
check_diff /tmp/ache-strpred.ache
emit_diff /tmp/ache-strpred.ache
reject "ends_with arity" 'fn main() { print(ends_with("a")) }'
check_diff /tmp/ache-reject.ache
reject "ends_with int arg" 'fn main() { print(ends_with("a", 1)) }'
check_diff /tmp/ache-reject.ache
reject "ends_with redefinition" 'fn ends_with(a: string, b: string) -> bool { return true } fn main() { }'
check_diff /tmp/ache-reject.ache
reject "replace arity" 'fn main() { print(replace("a", "b")) }'
check_diff /tmp/ache-reject.ache
reject "replace int arg" 'fn main() { print(replace("a", "b", 1)) }'
check_diff /tmp/ache-reject.ache
reject "replace redefinition" 'fn replace(a: string, b: string, c: string) -> string { return a } fn main() { }'
check_diff /tmp/ache-reject.ache
# index_of: byte index of the first hit (consistent with byte_at
# and slice), -1 when absent, 0 for an empty needle like contains
printf 'fn main() { print(index_of("hello world", "world")) print(index_of("hello", "z")) print(index_of("hello", "")) print(index_of("", "")) print(index_of("", "a")) print(index_of("aaa", "aa")) print(index_of("abcabc", "bc")) print(index_of("hello", "hello!")) print(slice("hello world", index_of("hello world", "world"), 11)) }\n' > /tmp/ache-indexof.ache
./seed/ache emit-c /tmp/ache-indexof.ache > /tmp/ache-indexof.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-indexof /tmp/ache-indexof.c
[ "$(/tmp/ache-indexof)" = "6
-1
0
0
-1
0
1
-1
world" ] || { echo "FAIL index_of"; exit 1; }
check_diff /tmp/ache-indexof.ache
emit_diff /tmp/ache-indexof.ache
reject "index_of arity" 'fn main() { print(index_of("a")) }'
check_diff /tmp/ache-reject.ache
reject "index_of int arg" 'fn main() { print(index_of("a", 1)) }'
check_diff /tmp/ache-reject.ache
reject "index_of redefinition" 'fn index_of(a: string, b: string) -> int { return 0 } fn main() { }'
check_diff /tmp/ache-reject.ache
# last_index_of: byte index of the last hit, -1 when absent or the
# needle is longer than the string, len(s) for an empty needle
# (mirroring index_of at 0); overlapping hits count
printf 'fn main() { print(last_index_of("hello world hello", "hello")) print(last_index_of("hello", "z")) print(last_index_of("hello", "")) print(last_index_of("", "")) print(last_index_of("", "a")) print(last_index_of("aaa", "aa")) print(last_index_of("abcabc", "bc")) print(last_index_of("hello", "hello!")) print(last_index_of("/a/b/c", "/")) print(slice("/a/b/c", last_index_of("/a/b/c", "/") + 1, 6)) }\n' > /tmp/ache-lastindexof.ache
./seed/ache emit-c /tmp/ache-lastindexof.ache > /tmp/ache-lastindexof.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-lastindexof /tmp/ache-lastindexof.c
[ "$(/tmp/ache-lastindexof)" = "12
-1
5
0
-1
1
4
-1
4
c" ] || { echo "FAIL last_index_of"; exit 1; }
check_diff /tmp/ache-lastindexof.ache
emit_diff /tmp/ache-lastindexof.ache
reject "last_index_of arity" 'fn main() { print(last_index_of("a")) }'
check_diff /tmp/ache-reject.ache
reject "last_index_of int arg" 'fn main() { print(last_index_of("a", 1)) }'
check_diff /tmp/ache-reject.ache
reject "last_index_of redefinition" 'fn last_index_of(a: string, b: string) -> int { return 0 } fn main() { }'
check_diff /tmp/ache-reject.ache
# index_of_from: first hit at or after start, -1 when absent;
# an empty needle matches at start (mirroring index_of at 0),
# and start at len(s) is valid while past it traps like slice
printf 'fn main() { print(index_of_from("abcabc", "bc", 0)) print(index_of_from("abcabc", "bc", 2)) print(index_of_from("abcabc", "bc", 5)) print(index_of_from("hello", "", 3)) print(index_of_from("hello", "", 5)) print(index_of_from("hello", "o", 5)) print(index_of_from("", "", 0)) print(index_of_from("aaa", "aa", 1)) print(index_of_from("aaa", "aa", 2)) }\n' > /tmp/ache-indexfrom.ache
./seed/ache emit-c /tmp/ache-indexfrom.ache > /tmp/ache-indexfrom.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-indexfrom /tmp/ache-indexfrom.c
[ "$(/tmp/ache-indexfrom)" = "1
4
-1
3
5
-1
0
1
-1" ] || { echo "FAIL index_of_from"; exit 1; }
check_diff /tmp/ache-indexfrom.ache
emit_diff /tmp/ache-indexfrom.ache
printf 'fn main() { print(index_of_from("hello", "l", len("hello") + 1)) }\n' > /tmp/ache-indexfrom-oob.ache
./seed/ache emit-c /tmp/ache-indexfrom-oob.ache > /tmp/ache-indexfrom-oob.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-indexfrom-oob /tmp/ache-indexfrom-oob.c
if /tmp/ache-indexfrom-oob > /dev/null 2> /tmp/ache-indexfrom-oob.err; then echo "FAIL index_of_from past end ran"; exit 1; fi
grep -q "index_of_from out of bounds" /tmp/ache-indexfrom-oob.err || { echo "FAIL index_of_from past end message"; exit 1; }
emit_diff /tmp/ache-indexfrom-oob.ache
printf 'fn main() { print(index_of_from("hello", "l", 0 - len("hello"))) }\n' > /tmp/ache-indexfrom-neg.ache
./seed/ache emit-c /tmp/ache-indexfrom-neg.ache > /tmp/ache-indexfrom-neg.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-indexfrom-neg /tmp/ache-indexfrom-neg.c
if /tmp/ache-indexfrom-neg > /dev/null 2> /tmp/ache-indexfrom-neg.err; then echo "FAIL index_of_from negative ran"; exit 1; fi
grep -q "index_of_from out of bounds" /tmp/ache-indexfrom-neg.err || { echo "FAIL index_of_from negative message"; exit 1; }
emit_diff /tmp/ache-indexfrom-neg.ache
reject "index_of_from arity" 'fn main() { print(index_of_from("a", "b")) }'
check_diff /tmp/ache-reject.ache
reject "index_of_from int arg" 'fn main() { print(index_of_from("a", 1, 0)) }'
check_diff /tmp/ache-reject.ache
reject "index_of_from string start" 'fn main() { print(index_of_from("a", "b", "c")) }'
check_diff /tmp/ache-reject.ache
reject "index_of_from redefinition" 'fn index_of_from(a: string, b: string, c: int) -> int { return 0 } fn main() { }'
check_diff /tmp/ache-reject.ache
# repetitive text must stay linear (KMP): rescanning from every
# start compares ~10^12 bytes here and blows the timeout
printf 'fn main() { let s = repeat("a", 4000000) print(last_index_of(s, repeat("a", 2000000) + "b")) print(last_index_of(s, repeat("a", 2000000))) }\n' > /tmp/ache-lio-big.ache
./seed/ache emit-c /tmp/ache-lio-big.ache > /tmp/ache-lio-big.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-lio-big /tmp/ache-lio-big.c
[ "$($TO /tmp/ache-lio-big)" = "-1
2000000" ] || { echo "FAIL last_index_of repetitive"; exit 1; }
# the memchr skip between partial matches: a first byte that never
# occurs, one that stops occurring after the last hit, and partial
# matches that fall back to j == 0 mid-scan
printf 'fn main() { print(last_index_of("hello world", "zebra")) print(last_index_of("abcxxxxxx", "abc")) print(last_index_of("ababa", "aba")) print(last_index_of("aaaaabaaaaa", "aaab")) print(last_index_of("xyz", "y")) }\n' > /tmp/ache-lio-skip.ache
./seed/ache emit-c /tmp/ache-lio-skip.ache > /tmp/ache-lio-skip.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-lio-skip /tmp/ache-lio-skip.c
[ "$(/tmp/ache-lio-skip)" = "-1
0
2
2
1" ] || { echo "FAIL last_index_of skip"; /tmp/ache-lio-skip; exit 1; }
emit_diff /tmp/ache-lio-skip.ache
# count: non-overlapping occurrences left to right (like replace);
# an empty needle matches at every position, len(s) + 1 in all,
# mirroring index_of at 0 and last_index_of at len(s)
printf 'fn main() { print(count("hello world hello", "hello")) print(count("aaaa", "aa")) print(count("aaa", "aa")) print(count("hello", "z")) print(count("hello", "")) print(count("", "")) print(count("", "a")) print(count("abcabcabc", "abc")) print(count("a,b,c", ",")) }\n' > /tmp/ache-count.ache
./seed/ache emit-c /tmp/ache-count.ache > /tmp/ache-count.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-count /tmp/ache-count.c
[ "$(/tmp/ache-count)" = "2
2
1
0
6
1
0
3
2" ] || { echo "FAIL count"; exit 1; }
check_diff /tmp/ache-count.ache
emit_diff /tmp/ache-count.ache
reject "count arity" 'fn main() { print(count("a")) }'
check_diff /tmp/ache-reject.ache
reject "count int arg" 'fn main() { print(count("a", 1)) }'
check_diff /tmp/ache-reject.ache
reject "count redefinition" 'fn count(a: string, b: string) -> int { return 0 } fn main() { }'
check_diff /tmp/ache-reject.ache
# is_digit/is_alpha/is_space: ASCII byte predicates over int byte
# values; is_alpha is letters only (underscore is not alpha), and
# is_space is exactly the trim/fields set (space, tab, LF, CR) --
# vertical tab and form feed are not space here. Out-of-byte-range
# values are simply false, never a trap.
printf 'fn main() { print(is_digit(48)) print(is_digit(57)) print(is_digit(47)) print(is_digit(58)) print(is_alpha(65)) print(is_alpha(90)) print(is_alpha(97)) print(is_alpha(122)) print(is_alpha(95)) print(is_alpha(91)) print(is_space(32)) print(is_space(9)) print(is_space(10)) print(is_space(13)) print(is_space(11)) print(is_space(12)) print(is_digit(-1)) print(is_alpha(200)) print(is_space(0)) }\n' > /tmp/ache-pred.ache
./seed/ache emit-c /tmp/ache-pred.ache > /tmp/ache-pred.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-pred /tmp/ache-pred.c
[ "$(/tmp/ache-pred)" = "1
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
check_diff /tmp/ache-pred.ache
emit_diff /tmp/ache-pred.ache
reject "is_digit string arg" 'fn main() { print(is_digit("a")) }'
check_diff /tmp/ache-reject.ache
reject "is_alpha arity" 'fn main() { print(is_alpha(65, 66)) }'
check_diff /tmp/ache-reject.ache
reject "is_space redefinition" 'fn is_space(c: int) -> bool { return true } fn main() { }'
check_diff /tmp/ache-reject.ache
# is_nan/is_inf/is_finite classify floats without libm: exactly one
# of is_nan, is_inf, is_finite holds for any value, including the
# largest finite literal and both zeros
printf 'fn main() { let nan = 0.0 / 0.0 let inf = parse_float("inf") print(is_nan(nan)) print(is_nan(1.5)) print(is_nan(inf)) print(is_inf(inf)) print(is_inf(-inf)) print(is_inf(parse_float("1.7976931348623157e308"))) print(is_inf(0.0)) print(is_finite(1.5)) print(is_finite(-0.0)) print(is_finite(inf)) print(is_finite(nan)) print(is_finite(parse_float("5e-324"))) }\n' > /tmp/ache-floatclass.ache
./seed/ache emit-c /tmp/ache-floatclass.ache > /tmp/ache-floatclass.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-floatclass /tmp/ache-floatclass.c
[ "$(/tmp/ache-floatclass)" = "1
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
1" ] || { echo "FAIL float classification"; /tmp/ache-floatclass; exit 1; }
check_diff /tmp/ache-floatclass.ache
emit_diff /tmp/ache-floatclass.ache
reject "is_nan int arg" 'fn main() { print(is_nan(1)) }'
check_diff /tmp/ache-reject.ache
reject "is_inf arity" 'fn main() { print(is_inf(1.0, 2.0)) }'
check_diff /tmp/ache-reject.ache
reject "is_finite redefinition" 'fn is_finite(x: float) -> bool { return true } fn main() { }'
check_diff /tmp/ache-reject.ache
# floor/ceil round without libm: signed zero survives (ceil of a
# negative fraction is -0), values at and past 2^52 are already
# integral and pass through, nan/inf pass through, subnormals round
# to the nearest integer on their side of zero
printf 'fn main() { print(floor(1.5)) print(floor(-1.5)) print(ceil(1.5)) print(ceil(-1.5)) print(floor(-0.5)) print(ceil(-0.5)) print(floor(0.5)) print(ceil(0.5)) print(floor(-0.0)) print(ceil(-0.0)) print(floor(2.0)) print(ceil(-2.0)) print(floor(4503599627370495.5)) print(ceil(-4503599627370495.5)) print(floor(parse_float("1e308"))) print(is_nan(floor(0.0 / 0.0))) print(is_inf(ceil(parse_float("inf")))) print(floor(parse_float("5e-324"))) print(ceil(parse_float("-5e-324"))) }\n' > /tmp/ache-floorceil.ache
./seed/ache emit-c /tmp/ache-floorceil.ache > /tmp/ache-floorceil.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-floorceil /tmp/ache-floorceil.c
[ "$(/tmp/ache-floorceil)" = "1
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
-0" ] || { echo "FAIL floor/ceil"; /tmp/ache-floorceil; exit 1; }
check_diff /tmp/ache-floorceil.ache
emit_diff /tmp/ache-floorceil.ache
reject "floor int arg" 'fn main() { print(floor(1)) }'
check_diff /tmp/ache-reject.ache
reject "ceil arity" 'fn main() { print(ceil(1.0, 2.0)) }'
check_diff /tmp/ache-reject.ache
reject "floor redefinition" 'fn floor(x: float) -> float { return x } fn main() { }'
check_diff /tmp/ache-reject.ache
# sqrt is correctly rounded without libm (integer root of the
# scaled mantissa): exact on perfect squares, -0 stays -0, a
# negative input is nan, inf and subnormal inputs round right
printf 'fn main() { print(sqrt(2.0)) print(sqrt(4.0)) print(sqrt(0.25)) print(sqrt(0.0)) print(sqrt(-0.0)) print(is_nan(sqrt(-1.0))) print(sqrt(parse_float("inf"))) print(sqrt(1e308)) print(sqrt(parse_float("5e-324"))) print(sqrt(152399025.0)) }\n' > /tmp/ache-sqrt.ache
./seed/ache emit-c /tmp/ache-sqrt.ache > /tmp/ache-sqrt.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-sqrt /tmp/ache-sqrt.c
[ "$(/tmp/ache-sqrt)" = "1.41421
2
0.5
0
-0
1
inf
1e+154
2.22276e-162
12345" ] || { echo "FAIL sqrt"; /tmp/ache-sqrt; exit 1; }
check_diff /tmp/ache-sqrt.ache
emit_diff /tmp/ache-sqrt.ache
reject "sqrt int arg" 'fn main() { print(sqrt(4)) }'
check_diff /tmp/ache-reject.ache
reject "sqrt redefinition" 'fn sqrt(x: float) -> float { return x } fn main() { }'
check_diff /tmp/ache-reject.ache
# len/byte_at/slice share a one-entry string-length cache:
# alternating strings must never see each other's length, and
# bounds traps stay exact
printf 'fn main() { let a = "hello" let b = "hi" let mut i = 0 let mut sum = 0 while i < 1000 { sum += len(a) + len(b) + byte_at(a, 4) + byte_at(b, 1) i += 1 } print(sum) print(slice(a, 1, 3)) print(slice(b, 0, 2)) print(len("")) print(len(a + b)) }\n' > /tmp/ache-strlencache.ache
./seed/ache emit-c /tmp/ache-strlencache.ache > /tmp/ache-strlencache.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-strlencache /tmp/ache-strlencache.c
[ "$(/tmp/ache-strlencache)" = "223000
el
hi
0
7" ] || { echo "FAIL string length cache"; /tmp/ache-strlencache; exit 1; }
check_diff /tmp/ache-strlencache.ache
emit_diff /tmp/ache-strlencache.ache
printf 'fn main() { let a = "hello" print(len(a)) print(byte_at(a, 5)) }\n' > /tmp/ache-byteoob.ache
./seed/ache emit-c /tmp/ache-byteoob.ache > /tmp/ache-byteoob.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-byteoob /tmp/ache-byteoob.c
rc=0; /tmp/ache-byteoob > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL byte_at bounds after cache rc=$rc"; exit 1; }
# upper/lower fold ASCII only; digits, punctuation and non-ASCII
# bytes pass through, the input string is not mutated
printf 'fn main() { let s = "Hello, World! 123" print(upper(s)) print(lower(s)) print(s) print(upper("")) print(lower("ABC xyz")) print(upper("a-z A-Z")) }\n' > /tmp/ache-case.ache
./seed/ache emit-c /tmp/ache-case.ache > /tmp/ache-case.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-case /tmp/ache-case.c
[ "$(/tmp/ache-case)" = "HELLO, WORLD! 123
hello, world! 123
Hello, World! 123

abc xyz
A-Z A-Z" ] || { echo "FAIL upper/lower"; exit 1; }
check_diff /tmp/ache-case.ache
emit_diff /tmp/ache-case.ache
reject "upper arity" 'fn main() { print(upper()) }'
check_diff /tmp/ache-reject.ache
reject "lower int arg" 'fn main() { print(lower(1)) }'
check_diff /tmp/ache-reject.ache
reject "upper redefinition" 'fn upper(s: string) -> string { return s } fn main() { }'
check_diff /tmp/ache-reject.ache
reject "lower redefinition" 'fn lower(s: string) -> string { return s } fn main() { }'
check_diff /tmp/ache-reject.ache
# repeat: zero or negative count and an empty string give "",
# an unallocatable result traps instead of wrapping the size
printf 'fn main() { print(repeat("ab", 3)) print(repeat("x", 1)) print(len(repeat("ab", 0))) print(len(repeat("ab", -2))) print(len(repeat("", 5))) print(repeat("-", 5)) }\n' > /tmp/ache-repeat.ache
./seed/ache emit-c /tmp/ache-repeat.ache > /tmp/ache-repeat.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-repeat /tmp/ache-repeat.c
[ "$(/tmp/ache-repeat)" = "ababab
x
0
0
0
-----" ] || { echo "FAIL repeat"; exit 1; }
check_diff /tmp/ache-repeat.ache
emit_diff /tmp/ache-repeat.ache
printf 'fn main() { print(repeat("ab", 9223372036854775807)) }\n' > /tmp/ache-repeat-big.ache
./seed/ache emit-c /tmp/ache-repeat-big.ache > /tmp/ache-repeat-big.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-repeat-big /tmp/ache-repeat-big.c
rc=0; /tmp/ache-repeat-big > /dev/null 2> /tmp/ache-repeat-big.err || rc=$?
[ $rc -eq 1 ] && grep -q "repeat: result too large" /tmp/ache-repeat-big.err || { echo "FAIL repeat overflow rc=$rc"; exit 1; }
# a count under the size cap but far beyond allocatable memory
# must trap as out of memory (the checked allocator), not write
# through a null malloc result; "result too large" is only the
# size-cap trap above, matching the native backend's two traps
printf 'fn main() { print(repeat("a", 4000000000000000000)) }\n' > /tmp/ache-repeat-oom.ache
./seed/ache emit-c /tmp/ache-repeat-oom.ache > /tmp/ache-repeat-oom.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-repeat-oom /tmp/ache-repeat-oom.c
rc=0; /tmp/ache-repeat-oom > /dev/null 2> /tmp/ache-repeat-oom.err || rc=$?
[ $rc -eq 1 ] && grep -qx "out of memory" /tmp/ache-repeat-oom.err || { echo "FAIL repeat oom rc=$rc"; exit 1; }
reject "repeat arity" 'fn main() { print(repeat("a")) }'
check_diff /tmp/ache-reject.ache
reject "repeat string count" 'fn main() { print(repeat("a", "b")) }'
check_diff /tmp/ache-reject.ache
reject "repeat redefinition" 'fn repeat(s: string, n: int) -> string { return s } fn main() { }'
check_diff /tmp/ache-reject.ache
# trim_chars: byte cutset from both ends; empty cutset is the
# identity, an all-cutset string trims to ""
printf 'fn main() { print(trim_chars("xxhelloxy", "xy")) print(trim_chars("  hi  ", "")) print(len(trim_chars("aaa", "a"))) print(trim_chars("abca", "ac")) print(trim_chars("", "x")) }\n' > /tmp/ache-trimchars.ache
./seed/ache emit-c /tmp/ache-trimchars.ache > /tmp/ache-trimchars.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-trimchars /tmp/ache-trimchars.c
[ "$(/tmp/ache-trimchars)" = "hello
  hi  
0
b" ] || { echo "FAIL trim_chars"; exit 1; }
check_diff /tmp/ache-trimchars.ache
emit_diff /tmp/ache-trimchars.ache
reject "trim_chars arity" 'fn main() { print(trim_chars("a")) }'
check_diff /tmp/ache-reject.ache
reject "trim_chars int cutset" 'fn main() { print(trim_chars("a", 1)) }'
check_diff /tmp/ache-reject.ache
reject "trim_chars redefinition" 'fn trim_chars(s: string, c: string) -> string { return s } fn main() { }'
check_diff /tmp/ache-reject.ache
# a long cutset must not make trim_chars quadratic: the cutset is
# tabled once, so 100k of string against 100k of cutset is instant
printf 'fn main() { print(len(trim_chars(repeat("a", 100000), repeat("b", 100000) + "a"))) print(len(trim_chars(repeat("ab", 50000), repeat("c", 100000)))) }\n' > /tmp/ache-trimchars-big.ache
./seed/ache emit-c /tmp/ache-trimchars-big.ache > /tmp/ache-trimchars-big.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-trimchars-big /tmp/ache-trimchars-big.c
[ "$($TO /tmp/ache-trimchars-big)" = "0
100000" ] || { echo "FAIL trim_chars long cutset"; exit 1; }
emit_diff /tmp/ache-trimchars-big.ache
# alternating len/byte_at/ends_with over two long strings must
# stay linear: the length cache has 64 slots, so neither string
# evicts the other (one entry made this quadratic)
printf 'fn main() { let a = repeat("a", 200000) let b = repeat("b", 200000) let mut sum = 0 let mut i = 0 while i < 200000 { sum += byte_at(a, i) + byte_at(b, i) + len(a) + len(b) if ends_with(a, "a") { sum += 1 } i += 1 } print(sum) }\n' > /tmp/ache-lencache.ache
./seed/ache emit-c /tmp/ache-lencache.ache > /tmp/ache-lencache.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-lencache /tmp/ache-lencache.c
[ "$($TO /tmp/ache-lencache)" = "80039200000" ] || { echo "FAIL length cache alternation"; exit 1; }
emit_diff /tmp/ache-lencache.ache
# pad_left/pad_right: byte width, pad string cycles and truncates;
# already-wide and negative widths pass through, an empty pad traps
# only when padding is needed, huge widths trap instead of wrapping
printf 'fn main() { print(pad_left("42", 5, "0")) print(pad_right("ab", 5, "xy")) print(pad_left("hello", 3, "0")) print(pad_right("hi", -1, "x")) print(pad_left("hi", 2, "")) print(pad_left("", 3, "ab")) }\n' > /tmp/ache-pad.ache
./seed/ache emit-c /tmp/ache-pad.ache > /tmp/ache-pad.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-pad /tmp/ache-pad.c
[ "$(/tmp/ache-pad)" = "00042
abxyx
hello
hi
hi
aba" ] || { echo "FAIL pad"; exit 1; }
check_diff /tmp/ache-pad.ache
emit_diff /tmp/ache-pad.ache
printf 'fn main() { print(pad_left("a", 5, "")) }\n' > /tmp/ache-pad-empty.ache
./seed/ache emit-c /tmp/ache-pad-empty.ache > /tmp/ache-pad-empty.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-pad-empty /tmp/ache-pad-empty.c
rc=0; /tmp/ache-pad-empty > /dev/null 2> /tmp/ache-pad-empty.err || rc=$?
[ $rc -eq 1 ] && grep -q "pad_left: empty pad" /tmp/ache-pad-empty.err || { echo "FAIL pad empty rc=$rc"; exit 1; }
printf 'fn main() { print(pad_right("a", 9223372036854775807, "x")) }\n' > /tmp/ache-pad-big.ache
./seed/ache emit-c /tmp/ache-pad-big.ache > /tmp/ache-pad-big.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-pad-big /tmp/ache-pad-big.c
rc=0; /tmp/ache-pad-big > /dev/null 2> /tmp/ache-pad-big.err || rc=$?
[ $rc -eq 1 ] && grep -q "pad_right: result too large" /tmp/ache-pad-big.err || { echo "FAIL pad big rc=$rc"; exit 1; }
reject "pad_left arity" 'fn main() { print(pad_left("a", 5)) }'
check_diff /tmp/ache-reject.ache
reject "pad_right string width" 'fn main() { print(pad_right("a", "5", "x")) }'
check_diff /tmp/ache-reject.ache
reject "pad_left redefinition" 'fn pad_left(s: string, w: int, p: string) -> string { return s } fn main() { }'
check_diff /tmp/ache-reject.ache
# underscore and leading-zero decimal literals: underscores are
# separators and leading zeros are decimal, never C octal, so
# 0_010 and 010 are ten (not eight), 0_08 is eight, and an
# all-zero spelling like 0_ is zero, never a bare LL in the
# emitted C. Match arms key and compare by that same decimal
# value, and pack keeps the source spelling for the loader.
printf 'fn main() { print(0_010) print(0_08) print(0_) print(000_) print(00_010) print(0__010) print(010) print(-0_010) print(0_0) print(0_010.5) print(0_.5) print(0_0e1_0) print(0x_010) print(-0_9223372036854775808) print(match 10 { 0_010 => 1, _ => 2 }) print(match 8 { 010 => 1, 0_08 => 2, _ => 3 }) }\n' > /tmp/ache-zerolit.ache
./seed/ache emit-c /tmp/ache-zerolit.ache > /tmp/ache-zerolit.c 2> /tmp/ache-zerolit.err
[ ! -s /tmp/ache-zerolit.err ] || { echo "FAIL zerolit emit stderr"; cat /tmp/ache-zerolit.err; exit 1; }
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-zerolit /tmp/ache-zerolit.c
[ "$(/tmp/ache-zerolit 2> /tmp/ache-zerolit-run.err)" = "10
8
0
0
10
10
10
-10
0
10.5
0.5
0
16
-9223372036854775808
1
2" ] && [ ! -s /tmp/ache-zerolit-run.err ] || { echo "FAIL underscore leading-zero literals"; /tmp/ache-zerolit; exit 1; }
./seed/ache lex /tmp/ache-zerolit.ache > /tmp/ache-seed.tokens
/tmp/ache-lex /tmp/ache-zerolit.ache > /tmp/ache-self.tokens
diff /tmp/ache-seed.tokens /tmp/ache-self.tokens
./seed/ache parse /tmp/ache-zerolit.ache > /tmp/ache-seed.ast
/tmp/ache-parse /tmp/ache-zerolit.ache > /tmp/ache-self.ast
diff /tmp/ache-seed.ast /tmp/ache-self.ast
check_diff /tmp/ache-zerolit.ache
emit_diff /tmp/ache-zerolit.ache
./seed/ache pack /tmp/ache-zerolit.ache /tmp/ache-zerolit.acheb > /dev/null
./seed/ache info /tmp/ache-zerolit.acheb > /dev/null
./seed/ache dump /tmp/ache-zerolit.acheb > /tmp/ache-zerolit.dump
diff /tmp/ache-seed.ast /tmp/ache-zerolit.dump
# duplicate arms by decimal value: 0_010 duplicates 10 and 010,
# 0_ duplicates 0 and -0_; exact rc, empty stdout, exact stderr
printf 'fn main() { print(match 10 { 0_010 => 1, 10 => 2, _ => 3 }) }\n' > /tmp/ache-zerolitdup.ache
rc=0; ./seed/ache check /tmp/ache-zerolitdup.ache > /tmp/ache-seed.out 2> /tmp/ache-seed.err || rc=$?
[ $rc -eq 1 ] && [ ! -s /tmp/ache-seed.out ] && [ "$(cat /tmp/ache-seed.err)" = "error 1:45: duplicate match arm in 'match'" ] || { echo "FAIL zerolit duplicate rc=$rc"; cat /tmp/ache-seed.out /tmp/ache-seed.err; exit 1; }
check_diff /tmp/ache-zerolitdup.ache
emit_diff /tmp/ache-zerolitdup.ache
for dup in 'match 10 { 010 => 1, 0_010 => 2, _ => 3 }' \
           'match 0 { 0_ => 1, 0 => 2, _ => 3 }' \
           'match 0 { -0_ => 1, 0_0 => 2, _ => 3 }' \
           'match 0 - 9223372036854775807 - 1 { -0_9223372036854775808 => 1, -9223372036854775808 => 2, _ => 3 }'; do
    printf 'fn main() { print(%s) }\n' "$dup" > /tmp/ache-zerolitdup.ache
    expect_fail 1 "duplicate zerolit pattern accepted: $dup" ./seed/ache check /tmp/ache-zerolitdup.ache 2>/dev/null
    check_diff /tmp/ache-zerolitdup.ache
    emit_diff /tmp/ache-zerolitdup.ache
done
# the range check reads the same decimal value: the one-past
# magnitude is out of range bare and under a minus alike
reject "zerolit out of range" 'fn main() { print(0_9223372036854775808) }'
check_diff /tmp/ache-reject.ache
emit_diff /tmp/ache-reject.ache
reject "zerolit negative out of range" 'fn main() { print(-0_9223372036854775809) }'
check_diff /tmp/ache-reject.ache
emit_diff /tmp/ache-reject.ache
# a long run of zeros and underscores still emits in bulk
{ printf 'fn main() { print(0_'; head -c 200000 /dev/zero | tr '\0' '0'; printf '_1) }\n'; } > /tmp/ache-zerolitlong.ache
check_diff /tmp/ache-zerolitlong.ache
emit_diff /tmp/ache-zerolitlong.ache
# hex integer literals: 0x/0X, underscores between digits, value
# capped at int64 max like decimal; match patterns key by value,
# so 0x10 duplicates 16 and -0x0 duplicates 0
printf 'fn main() { print(0xFF) print(0X10) print(0xdead_beef) print(0x0) print(-0xA) print(0x7FFFFFFFFFFFFFFF) print(0xCC & 0x0F) let x = 0x2A print(match x { 0x2a => 1, _ => 0 }) }\n' > /tmp/ache-hex.ache
./seed/ache emit-c /tmp/ache-hex.ache > /tmp/ache-hex.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-hex /tmp/ache-hex.c
[ "$(/tmp/ache-hex)" = "255
16
3735928559
0
-10
9223372036854775807
12
1" ] || { echo "FAIL hex literals"; exit 1; }
./seed/ache lex /tmp/ache-hex.ache > /tmp/ache-seed.tokens
/tmp/ache-lex /tmp/ache-hex.ache > /tmp/ache-self.tokens
diff /tmp/ache-seed.tokens /tmp/ache-self.tokens
./seed/ache parse /tmp/ache-hex.ache > /tmp/ache-seed.ast
/tmp/ache-parse /tmp/ache-hex.ache > /tmp/ache-self.ast
diff /tmp/ache-seed.ast /tmp/ache-self.ast
check_diff /tmp/ache-hex.ache
emit_diff /tmp/ache-hex.ache
printf 'fn main() { print(0x) }\n' > /tmp/ache-badhex.ache
se=0; ./seed/ache lex /tmp/ache-badhex.ache > /tmp/ache-seed.out 2> /tmp/ache-seed.err || se=$?
ee=0; /tmp/ache-lex /tmp/ache-badhex.ache > /tmp/ache-self.out 2> /tmp/ache-self.err || ee=$?
[ $se -eq 1 ] && [ $ee -eq 1 ] || { echo "FAIL bad hex exit ($se/$ee)"; exit 1; }
[ ! -s /tmp/ache-seed.out ] && [ ! -s /tmp/ache-self.out ] || { echo "FAIL bad hex stdout not empty"; exit 1; }
diff /tmp/ache-seed.err /tmp/ache-self.err
check_diff /tmp/ache-badhex.ache
emit_diff /tmp/ache-badhex.ache
reject "hex underscore only" 'fn main() { print(0x_) }'
check_diff /tmp/ache-reject.ache
reject "hex out of range" 'fn main() { print(0x8000000000000000) }'
# float literals out of double range are rejected like oversized
# ints: overflow to inf and underflow of a nonzero literal to zero
# would otherwise trip gcc -Woverflow under -Werror or silently
# change the value; rounding to the largest finite double or to a
# subnormal stays legal
{ printf 'fn main() { print('; head -c 400 /dev/zero | tr '\0' 9; printf '.0) }\n'; } > /tmp/ache-floatbig.ache
expect_fail 1 "float overflow accepted" ./seed/ache check /tmp/ache-floatbig.ache 2>/dev/null
check_diff /tmp/ache-floatbig.ache
emit_diff /tmp/ache-floatbig.ache
{ printf 'fn main() { print(0.'; head -c 400 /dev/zero | tr '\0' 0; printf '1) }\n'; } > /tmp/ache-floattiny.ache
expect_fail 1 "float underflow accepted" ./seed/ache check /tmp/ache-floattiny.ache 2>/dev/null
check_diff /tmp/ache-floattiny.ache
emit_diff /tmp/ache-floattiny.ache
{ printf 'fn main() { print(17976931348623157'; head -c 292 /dev/zero | tr '\0' 0; printf '.0) print(0.'; head -c 323 /dev/zero | tr '\0' 0; printf '5) }\n'; } > /tmp/ache-floatbound.ache
./seed/ache emit-c /tmp/ache-floatbound.ache > /tmp/ache-floatbound.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-floatbound /tmp/ache-floatbound.c
[ "$(/tmp/ache-floatbound)" = "1.79769e+308
4.94066e-324" ] || { echo "FAIL float boundary literals"; exit 1; }
check_diff /tmp/ache-floatbound.ache
emit_diff /tmp/ache-floatbound.ache
# exponent float literals: 1e3, 1.5e-3, 2E+2; a zero mantissa
# stays zero however large the exponent digits, and range checks
# apply to exponent form exactly as to plain form
printf 'fn main() { print(1e3) print(1.5e-3) print(2E+2) print(0e-999) print(0.0e999) print(str_float(1.7976931348623157e308)) print(str_float(5e-324)) print(1_0e1_0) }\n' > /tmp/ache-floatexp.ache
./seed/ache emit-c /tmp/ache-floatexp.ache > /tmp/ache-floatexp.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-floatexp /tmp/ache-floatexp.c
[ "$(/tmp/ache-floatexp)" = "1000
0.0015
200
0
0
1.7976931348623157e+308
5e-324
1e+11" ] || { echo "FAIL exponent float literals"; /tmp/ache-floatexp; exit 1; }
check_diff /tmp/ache-floatexp.ache
emit_diff /tmp/ache-floatexp.ache
reject "float bare exponent" 'fn main() { print(1e) }'
check_diff /tmp/ache-reject.ache
reject "float exponent sign only" 'fn main() { print(1.5e+) }'
check_diff /tmp/ache-reject.ache
reject "float exponent overflow" 'fn main() { print(1e999) }'
check_diff /tmp/ache-reject.ache
reject "float exponent underflow" 'fn main() { print(1e-999) }'
check_diff /tmp/ache-reject.ache
# float match arms key by value: exponent and plain spellings of
# one value duplicate, and -0e5 duplicates 0.0
reject "exponent duplicate arm" 'fn main() { print(match 1000.0 { 1e3 => 1, 1000.0 => 2, _ => 3 }) }'
check_diff /tmp/ache-reject.ache
reject "exponent case duplicate arm" 'fn main() { print(match 1000.0 { 1E3 => 1, 1e3 => 2, _ => 3 }) }'
check_diff /tmp/ache-reject.ache
reject "negative zero exponent arm" 'fn main() { print(match 0.0 { -0e5 => 1, 0.0 => 2, _ => 3 }) }'
check_diff /tmp/ache-reject.ache
printf 'fn main() { print(match 1.5e3 { 1e3 => 1, 1.5e3 => 2, _ => 3 }) }\n' > /tmp/ache-exparm.ache
./seed/ache emit-c /tmp/ache-exparm.ache > /tmp/ache-exparm.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-exparm /tmp/ache-exparm.c
[ "$(/tmp/ache-exparm)" = "2" ] || { echo "FAIL exponent match arm"; exit 1; }
check_diff /tmp/ache-exparm.ache
emit_diff /tmp/ache-exparm.ache
check_diff /tmp/ache-reject.ache
reject "hex duplicate arm" 'fn main() { let x = 16 print(match x { 0x10 => 1, 16 => 2, _ => 3 }) }'
check_diff /tmp/ache-reject.ache
reject "hex negative zero arm" 'fn main() { let x = 0 print(match x { -0x0 => 1, 0 => 2, _ => 3 }) }'
check_diff /tmp/ache-reject.ache
reject "hex trailing ident" 'fn main() { print(0x1g) }'
check_diff /tmp/ache-reject.ache
# stdout write failure must not exit 0 with the output silently
# lost: every command reports it as an IO error (exit 2) with a
# stderr diagnostic. /dev/full is Linux/BSD; skip where absent.
if [ -w /dev/full ]; then
    for args in "emit-c examples/fib.ache" "--help" "lex examples/fib.ache" \
            "parse examples/fib.ache" "check examples/fib.ache" \
            "info /tmp/ache-fib.acheb" "dump /tmp/ache-fib.acheb"; do
        rc=0; ./seed/ache $args > /dev/full 2> /tmp/ache-full.err || rc=$?
        [ $rc -eq 2 ] && grep -q "stdout: write failed" /tmp/ache-full.err || { echo "FAIL stdout /dev/full: $args rc=$rc"; exit 1; }
    done
fi
# generated programs follow the same rule on every exit path:
# fallthrough, return print(...), and exit(0) report a stdout or
# stderr write failure as exit 2; an explicit nonzero exit code
# is kept as-is
printf 'fn main() { print("hello") eprint("oops") }\n' > /tmp/ache-wfull.ache
./seed/ache emit-c /tmp/ache-wfull.ache > /tmp/ache-wfull.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-wfull /tmp/ache-wfull.c
emit_diff /tmp/ache-wfull.ache
printf 'fn main() { print("x") return print("y") }\n' > /tmp/ache-wfull2.ache
./seed/ache emit-c /tmp/ache-wfull2.ache > /tmp/ache-wfull2.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-wfull2 /tmp/ache-wfull2.c
printf 'fn main() { print("x") exit(0) }\n' > /tmp/ache-wfull3.ache
./seed/ache emit-c /tmp/ache-wfull3.ache > /tmp/ache-wfull3.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-wfull3 /tmp/ache-wfull3.c
printf 'fn main() { print("x") exit(3) }\n' > /tmp/ache-wfull4.ache
./seed/ache emit-c /tmp/ache-wfull4.ache > /tmp/ache-wfull4.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-wfull4 /tmp/ache-wfull4.c
# a valued return from main, and any exit code the OS reports
# as 0 (256), take the same delivery check as exit(0)
printf 'fn main() -> int { print("x") return 0 }\n' > /tmp/ache-wfull5.ache
./seed/ache emit-c /tmp/ache-wfull5.ache > /tmp/ache-wfull5.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-wfull5 /tmp/ache-wfull5.c
emit_diff /tmp/ache-wfull5.ache
printf 'fn main() { print("x") exit(256) }\n' > /tmp/ache-wfull6.ache
./seed/ache emit-c /tmp/ache-wfull6.ache > /tmp/ache-wfull6.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-wfull6 /tmp/ache-wfull6.c
emit_diff /tmp/ache-wfull6.ache
printf 'fn main() -> int { print("x") return 256 }\n' > /tmp/ache-wfull7.ache
./seed/ache emit-c /tmp/ache-wfull7.ache > /tmp/ache-wfull7.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-wfull7 /tmp/ache-wfull7.c
emit_diff /tmp/ache-wfull7.ache
if [ -w /dev/full ]; then
    rc=0; /tmp/ache-wfull > /dev/full 2> /tmp/ache-full.err || rc=$?
    [ $rc -eq 2 ] && grep -q "stdout: write failed" /tmp/ache-full.err || { echo "FAIL generated stdout /dev/full rc=$rc"; exit 1; }
    rc=0; /tmp/ache-wfull 2> /dev/full > /dev/null || rc=$?
    [ $rc -eq 2 ] || { echo "FAIL generated stderr /dev/full rc=$rc"; exit 1; }
    for prog in /tmp/ache-wfull2 /tmp/ache-wfull3 /tmp/ache-wfull5 /tmp/ache-wfull6 /tmp/ache-wfull7; do
        rc=0; $prog > /dev/full 2>/dev/null || rc=$?
        [ $rc -eq 2 ] || { echo "FAIL $prog /dev/full rc=$rc"; exit 1; }
    done
    rc=0; /tmp/ache-wfull4 > /dev/full 2>/dev/null || rc=$?
    [ $rc -eq 3 ] || { echo "FAIL exit(3) not kept rc=$rc"; exit 1; }
fi
for prog in /tmp/ache-wfull /tmp/ache-wfull5 /tmp/ache-wfull6 /tmp/ache-wfull7; do
    $prog > /dev/null 2>/dev/null || { echo "FAIL $prog normal exit"; exit 1; }
done
# a closed pipe is the same IO error, not a SIGPIPE death (141)
# with no diagnostic: seed CLI (emit-c and lex alike) and the
# generated program all ignore SIGPIPE and report exit 2.
# pipefail (set at the top) makes rc the failing side's status.
rc=0; ./seed/ache emit-c compiler/emit.ache 2> /tmp/ache-pipe.err | head -c 10 > /dev/null || rc=$?
[ $rc -eq 2 ] && grep -q "stdout: write failed" /tmp/ache-pipe.err || { echo "FAIL seed closed pipe rc=$rc"; exit 1; }
printf 'fn main() { for i in 0..20000 { print("0123456789") } }\n' > /tmp/ache-spam.ache
./seed/ache emit-c /tmp/ache-spam.ache > /tmp/ache-spam.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-spam /tmp/ache-spam.c
rc=0; /tmp/ache-spam 2> /tmp/ache-pipe.err | head -c 10 > /dev/null || rc=$?
[ $rc -eq 2 ] && grep -q "stdout: write failed" /tmp/ache-pipe.err || { echo "FAIL generated closed pipe rc=$rc"; exit 1; }
{ i=0; while [ $i -lt 5000 ]; do printf 'fn f%d() { print(12345) }\n' $i; i=$((i+1)); done; } > /tmp/ache-biglex.ache
rc=0; ./seed/ache lex /tmp/ache-biglex.ache 2> /tmp/ache-pipe.err | head -c 10 > /dev/null || rc=$?
[ $rc -eq 2 ] && grep -q "stdout: write failed" /tmp/ache-pipe.err || { echo "FAIL ache lex closed pipe rc=$rc"; exit 1; }
if [ -w /dev/full ]; then
    rc=0; ./seed/ache lex examples/vision/hello.ache > /dev/full 2> /tmp/ache-pipe.err || rc=$?
    [ $rc -eq 2 ] && grep -q "stdout: write failed" /tmp/ache-pipe.err || { echo "FAIL ache lex /dev/full rc=$rc"; exit 1; }
fi
# a file-size limit is the same IO error, not a SIGXFSZ death
# (153) with no diagnostic: all of them ignore SIGXFSZ too.
# ulimit -f units vary (512 or 1024 bytes); either is far below
# the output these produce.
rc=0; ( ulimit -f 1; ./seed/ache emit-c compiler/emit.ache > /tmp/ache-xfsz.out 2> /tmp/ache-pipe.err ) || rc=$?
[ $rc -eq 2 ] && grep -q "stdout: write failed" /tmp/ache-pipe.err || { echo "FAIL seed file-size limit rc=$rc"; exit 1; }
rc=0; ( ulimit -f 1; /tmp/ache-spam > /tmp/ache-xfsz.out 2> /tmp/ache-pipe.err ) || rc=$?
[ $rc -eq 2 ] && grep -q "stdout: write failed" /tmp/ache-pipe.err || { echo "FAIL generated file-size limit rc=$rc"; exit 1; }
rc=0; ( ulimit -f 1; ./seed/ache lex /tmp/ache-biglex.ache > /tmp/ache-xfsz.out 2> /tmp/ache-pipe.err ) || rc=$?
[ $rc -eq 2 ] && grep -q "stdout: write failed" /tmp/ache-pipe.err || { echo "FAIL ache lex file-size limit rc=$rc"; exit 1; }
# a raw CR byte inside a string is legal and keeps its value;
# codegen escapes it so the C literal stays valid under -Werror
printf 'fn main() { print(len("a\rb")) print("a\rb" == "a\\rb") print(match "x\ry" { "x\\ry" => 7, _ => 0 }) }\n' > /tmp/ache-rawcr.ache
./seed/ache emit-c /tmp/ache-rawcr.ache > /tmp/ache-rawcr.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-rawcr /tmp/ache-rawcr.c
[ "$(/tmp/ache-rawcr)" = "3
1
7" ] || { echo "FAIL raw CR string"; exit 1; }
check_diff /tmp/ache-rawcr.ache
emit_diff /tmp/ache-rawcr.ache
# trigraphs are ordinary bytes in an Ache string, never C
# trigraphs: ??/ must not become a backslash (which would turn
# "??/n" into a newline and "a??/" into an unterminated C
# string), and the other eight must survive byte for byte.
# \047 is printf's spelling of the ' in ??' -- a bare ' would
# end the single-quoted format string. Lex/parse/dump echo the
# token verbatim; only the emitted C breaks the sequence.
printf 'fn main() { print(len("??/n")) print("??/n") print(len("a??/")) print("a??/") print("???/") print(len("????/")) print("??=??(??)??!??<??>??-??\047") print(match "??/" { "??/" => 1, _ => 0 }) }\n' > /tmp/ache-trigraph.ache
./seed/ache lex /tmp/ache-trigraph.ache > /tmp/ache-seed.tokens 2> /tmp/ache-seed.err
[ ! -s /tmp/ache-seed.err ] || { echo "FAIL trigraph lex stderr not empty"; exit 1; }
grep -qF '"??/n"' /tmp/ache-seed.tokens || { echo "FAIL trigraph token text"; exit 1; }
/tmp/ache-lex /tmp/ache-trigraph.ache > /tmp/ache-self.tokens 2> /tmp/ache-self.err
diff /tmp/ache-seed.tokens /tmp/ache-self.tokens
diff /tmp/ache-seed.err /tmp/ache-self.err
./seed/ache emit-c /tmp/ache-trigraph.ache > /tmp/ache-trigraph.c 2> /tmp/ache-seed.err
[ ! -s /tmp/ache-seed.err ] || { echo "FAIL trigraph emit stderr not empty"; exit 1; }
grep -qF '?\?/n' /tmp/ache-trigraph.c || { echo "FAIL trigraph not escaped in C"; exit 1; }
printf '4\n??/n\n4\na??/\n???/\n5\n??=??(??)??!??<??>??-??\047\n1\n' > /tmp/ache-trigraph.expected
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-trigraph /tmp/ache-trigraph.c
rc=0; /tmp/ache-trigraph > /tmp/ache-trigraph.out 2> /tmp/ache-trigraph.err || rc=$?
[ $rc -eq 0 ] && [ ! -s /tmp/ache-trigraph.err ] || { echo "FAIL trigraph program rc=$rc"; cat /tmp/ache-trigraph.err; exit 1; }
cmp /tmp/ache-trigraph.expected /tmp/ache-trigraph.out || { echo "FAIL trigraph string bytes"; od -An -c /tmp/ache-trigraph.out; exit 1; }
# and with trigraph conversion actually enabled, not just warned about
cc -O2 -Wall -Wextra -Werror -trigraphs -o /tmp/ache-trigraph-tri /tmp/ache-trigraph.c
rc=0; /tmp/ache-trigraph-tri > /tmp/ache-trigraph.out 2> /tmp/ache-trigraph.err || rc=$?
[ $rc -eq 0 ] && [ ! -s /tmp/ache-trigraph.err ] || { echo "FAIL trigraph program (-trigraphs) rc=$rc"; cat /tmp/ache-trigraph.err; exit 1; }
cmp /tmp/ache-trigraph.expected /tmp/ache-trigraph.out || { echo "FAIL trigraph string bytes (-trigraphs)"; od -An -c /tmp/ache-trigraph.out; exit 1; }
check_diff /tmp/ache-trigraph.ache
emit_diff /tmp/ache-trigraph.ache
# a long run of trigraphs must not send the self-hosted emitter
# quadratic either; emit_diff byte-compares under the timeout
{ printf 'fn main() { print(len("'; head -c 60000 /dev/zero | tr '\0' '?' | sed 's/???/??\//g'; printf '")) }\n'; } > /tmp/ache-longtri.ache
emit_diff /tmp/ache-longtri.ache
# a long literal containing one raw CR must not send the
# self-hosted emitter quadratic (chr-by-chr += retained every
# prefix); emit_diff runs it under the timeout and byte-compares
{ printf 'fn main() { print(len("'; head -c 100000 /dev/zero | tr '\0' 'a'; printf '\r")) }\n'; } > /tmp/ache-longcr.ache
./seed/ache emit-c /tmp/ache-longcr.ache > /tmp/ache-longcr.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-longcr /tmp/ache-longcr.c
[ "$(/tmp/ache-longcr)" = "100001" ] || { echo "FAIL long raw CR literal"; exit 1; }
emit_diff /tmp/ache-longcr.ache
# string match arms duplicate by decoded value: a raw tab and
# the \t escape (likewise raw CR and \r) are the same arm
printf 'fn main() { print(match "a\tb" { "a\\tb" => 1, "a\tb" => 2, _ => 0 }) }\n' > /tmp/ache-dupstr.ache
rc=0; ./seed/ache check /tmp/ache-dupstr.ache 2>/dev/null || rc=$?
[ $rc -eq 1 ] || { echo "FAIL duplicate string arm tab rc=$rc"; exit 1; }
check_diff /tmp/ache-dupstr.ache
printf 'fn main() { print(match "a\rb" { "a\\rb" => 1, "a\rb" => 2, _ => 0 }) }\n' > /tmp/ache-dupstr2.ache
rc=0; ./seed/ache check /tmp/ache-dupstr2.ache 2>/dev/null || rc=$?
[ $rc -eq 1 ] || { echo "FAIL duplicate string arm CR rc=$rc"; exit 1; }
check_diff /tmp/ache-dupstr2.ache
printf 'fn main() { print(match "a\tb" { "a\\tb" => 1, "a\\rc" => 2, _ => 0 }) }\n' > /tmp/ache-nodupstr.ache
./seed/ache emit-c /tmp/ache-nodupstr.ache > /tmp/ache-nodupstr.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-nodupstr /tmp/ache-nodupstr.c
[ "$(/tmp/ache-nodupstr)" = "1" ] || { echo "FAIL distinct string arms"; exit 1; }
check_diff /tmp/ache-nodupstr.ache
emit_diff /tmp/ache-nodupstr.ache
# a long string arm containing an escape must not send the
# self-hosted checker quadratic either, and its decoded key must
# still collide with the same arm spelled with a raw tab
{ printf 'fn main() { print(match "x" { "'; head -c 100000 /dev/zero | tr '\0' 'a'; printf '\\t" => 1, "'; head -c 100000 /dev/zero | tr '\0' 'a'; printf '\t" => 2, _ => 0 }) }\n'; } > /tmp/ache-longarm.ache
rc=0; ./seed/ache check /tmp/ache-longarm.ache 2>/dev/null || rc=$?
[ $rc -eq 1 ] || { echo "FAIL duplicate long string arm rc=$rc"; exit 1; }
check_diff /tmp/ache-longarm.ache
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
./seed/ache emit-c compiler/elf.ache > /tmp/ache-elf.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-elf /tmp/ache-elf.c
/tmp/ache-elf /tmp/ache-hello
/tmp/ache-elf /tmp/ache-hello2
cmp /tmp/ache-hello /tmp/ache-hello2
# elf rejects extra arguments like every other tool, instead
# of silently ignoring everything past the output path
rm -f /tmp/ache-elf-extra-out
rc=0; /tmp/ache-elf /tmp/ache-elf-extra-out extra > /dev/null 2> /tmp/ache-cli.err || rc=$?
[ $rc -eq 2 ] || { echo "FAIL elf extra argument rc=$rc"; exit 1; }
grep -q "^usage:" /tmp/ache-cli.err || { echo "FAIL elf extra argument message"; exit 1; }
[ ! -e /tmp/ache-elf-extra-out ] || { echo "FAIL elf extra argument wrote output"; exit 1; }
rc=0; /tmp/ache-elf > /dev/null 2> /tmp/ache-cli.err || rc=$?
[ $rc -eq 2 ] || { echo "FAIL elf no argument rc=$rc"; exit 1; }
grep -q "^usage:" /tmp/ache-cli.err || { echo "FAIL elf no argument message"; exit 1; }
# elf --help prints usage instead of writing an executable
# literally named --help into the working directory
(cd /tmp && /tmp/ache-elf --help > /tmp/ache-cli.out 2> /tmp/ache-cli.err) || { echo "FAIL elf --help rc"; exit 1; }
grep -q "^usage:" /tmp/ache-cli.out || { echo "FAIL elf --help output"; exit 1; }
[ ! -e /tmp/--help ] || { echo "FAIL elf --help wrote a file"; exit 1; }
# same trap for --version/-V, and the version it prints must match
# the seed CLI's so the two cannot drift apart
for flag in --version -V; do
    (cd /tmp && /tmp/ache-elf $flag > /tmp/ache-cli.out 2> /tmp/ache-cli.err) || { echo "FAIL elf $flag rc"; exit 1; }
    [ "$(cat /tmp/ache-cli.out)" = "$(./seed/ache --version)" ] || { echo "FAIL elf $flag output"; cat /tmp/ache-cli.out; exit 1; }
    [ ! -e /tmp/$flag ] || { echo "FAIL elf $flag wrote a file"; exit 1; }
done
# defining a label twice is a code-generator bug: the build must
# fail and produce no output file, not silently retarget fixups
sed 's/label_define(msg)/label_define(msg)\n    label_define(msg)/' compiler/elf.ache > /tmp/ache-elf-dup.ache
./seed/ache emit-c /tmp/ache-elf-dup.ache > /tmp/ache-elf-dup.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-elf-dup /tmp/ache-elf-dup.c
rm -f /tmp/ache-dup-out
expect_fail 1 "duplicate label accepted" /tmp/ache-elf-dup /tmp/ache-dup-out 2>/dev/null
[ ! -e /tmp/ache-dup-out ] || { echo "FAIL duplicate label wrote output"; exit 1; }
[ "$(wc -c < /tmp/ache-hello)" -eq 20488 ] || { echo "FAIL elf size"; exit 1; }
if [ "$(uname -s)" = "Linux" ] && [ "$(uname -m)" = "x86_64" ]; then
    rmdir /tmp/ache-native-demo-dir 2>/dev/null || true
    rm -f /tmp/ache-native-demo-file /tmp/ache-native-demo-moved
    rc=0; out=$(/tmp/ache-hello) || rc=$?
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
    sed 's/emit_mov_imm32(rsi, 7) \/\/ checked divisor/emit_mov_imm32(rsi, 0) \/\/ checked divisor/' compiler/elf.ache > /tmp/ache-elf-trap0.ache
    sed 's/emit_call(mod_fn) \/\/ checked mod edge/emit_call(div_fn) \/\/ checked mod edge/' compiler/elf.ache > /tmp/ache-elf-trap1.ache
    sed 's/emit_mov_imm32(rsi, 63) \/\/ checked shift count/emit_mov_imm32(rsi, 64) \/\/ checked shift count/' compiler/elf.ache > /tmp/ache-elf-trap2.ache
    sed 's/emit_mov_imm32(rdi, 24) \/\/ arena alloc/emit_mov_imm(rdi, -1) \/\/ arena alloc/' compiler/elf.ache > /tmp/ache-elf-trap3.ache
    sed 's/emit_mov_imm32(rsi, 3) \/\/ byte_at last/emit_mov_imm32(rsi, 4) \/\/ byte_at last/' compiler/elf.ache > /tmp/ache-elf-trap4.ache
    sed 's/emit_mov_imm32(rdx, 3) \/\/ slice end/emit_mov_imm32(rdx, 5) \/\/ slice end/' compiler/elf.ache > /tmp/ache-elf-trap5.ache
    sed 's/emit_mov_imm32(rdi, 65) \/\/ chr demo/emit_mov_imm32(rdi, 0) \/\/ chr demo/' compiler/elf.ache > /tmp/ache-elf-trap6.ache
    sed 's/emit_bytes("123456")/emit_bytes("12x456")/' compiler/elf.ache > /tmp/ache-elf-trap7.ache
    sed 's/emit_bytes("-9223372036854775808")/emit_bytes("-9223372036854775809")/' compiler/elf.ache > /tmp/ache-elf-trap8.ache
    sed 's/emit_mov_imm64(rax, 0xFFFFFFFE, 0x7FFFFFFF)/emit_mov_imm64(rax, 5, 0)/' compiler/elf.ache > /tmp/ache-elf-trap9.ache
    sed 's/emit_lea_rip(rdx, str_r) \/\/ pad_left pad/emit_lea_rip(rdx, str_empty) \/\/ pad_left pad/' compiler/elf.ache > /tmp/ache-elf-trap10.ache
    sed 's/emit_mov_imm32(rsi, 7) \/\/ pad_left width/emit_mov_imm(rsi, 4611686018427387904) \/\/ pad_left width/' compiler/elf.ache > /tmp/ache-elf-trap11.ache
    sed 's/emit_mov_imm64(rax, 0xFFFFFFFF, 0xFFFFFFFF) \/\/ replace bound/emit_mov_imm64(rax, 5, 0) \/\/ replace bound/' compiler/elf.ache > /tmp/ache-elf-trap12.ache
    sed 's/emit_mov_imm32(rdi, 3) \/\/ sleep demo/emit_mov_imm(rdi, -1) \/\/ sleep demo/' compiler/elf.ache > /tmp/ache-elf-trap13.ache
    sed 's/emit_mov_imm32(rdx, 1) \/\/ index_of_from start/emit_mov_imm32(rdx, 5) \/\/ index_of_from start/' compiler/elf.ache > /tmp/ache-elf-trap14.ache
    for spec in "trap0 division by zero" "trap1 division overflow" "trap2 shift count out of range" "trap3 out of memory" "trap4 byte index out of bounds" "trap5 slice out of bounds" "trap6 chr out of range" "trap7 parse_int: invalid integer" "trap8 parse_int: integer out of range" "trap9 repeat: result too large" "trap10 pad_left: empty pad" "trap11 pad_left: result too large" "trap12 replace: result too large" "trap13 sleep_ms: negative duration" "trap14 index_of_from out of bounds"; do
        set -- $spec; name=$1; shift; want="$*"
        ./seed/ache emit-c /tmp/ache-elf-$name.ache > /tmp/ache-elf-$name.c
        cc -O2 -Wall -Wextra -Werror -o /tmp/ache-elf-$name /tmp/ache-elf-$name.c
        /tmp/ache-elf-$name /tmp/ache-elf-$name.bin
        rc=0; /tmp/ache-elf-$name.bin > /dev/null 2> /tmp/ache-elf-$name.err || rc=$?
        [ $rc -eq 1 ] && [ "$(cat /tmp/ache-elf-$name.err)" = "$want" ] || { echo "FAIL elf $name rc=$rc err=$(cat /tmp/ache-elf-$name.err)"; exit 1; }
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
