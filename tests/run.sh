#!/bin/bash
# pipefail: a crashing producer must not hide behind a succeeding diff.
set -eo pipefail
# Per-run scratch: every test artifact lives under $T, so parallel
# runs and leftovers from a crashed run can never collide, and a
# pre-planted symlink at a guessed path is never followed. The
# template is explicit because -t means different things to GNU
# and BSD mktemp; trailing X's only, a suffix after them is a GNU
# extension.
T=$(mktemp -d "${TMPDIR:-/tmp}/ache-tests.XXXXXXXX") || {
    echo "FAIL cannot create scratch dir under ${TMPDIR:-/tmp}"
    exit 1
}
# TMPDIR may be relative; pin $T to an absolute path so cleanup and
# child processes survive any cwd change. T is never reassigned
# below; it is exported for the python3 heredoc child.
case "$T" in
    /*) ;;
    *) T="$PWD/$T" ;;
esac
export T
# Preserve the exit code exactly: under set -e a failing rm in a
# bare EXIT trap would mask the real result. The kill reaps the
# one background job (the fifo writer) if the suite dies before
# it is read. Signal traps only normalize the status to
# 128+signal; the EXIT trap does the cleanup either way.
trap 'rc=$?; kill $(jobs -p) 2>/dev/null || true; rm -rf -- "$T" || true; exit "$rc"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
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
SEED="$T/seed"
cc -O2 -Wall -Wextra -Werror -o "$SEED" seed/ache.c
# Sync guard: the builtin name set is written three times (seed
# is_builtin_name, is_reserved in check.ache and emit.ache). Adding a
# builtin to fewer than all three must fail here, not drift silently.
# (Prelude byte-identity is already locked by emit_diff below.)
awk '/static int is_builtin_name/,/^}/' seed/ache.c | grep -o '"[a-z_][a-z_0-9]*"' | tr -d '"' | sort > "$T/ache-names-seed.txt"
awk '/fn is_reserved/,/^}/' compiler/check.ache | grep -o '"[a-z_][a-z_0-9]*"' | tr -d '"' | sort > "$T/ache-names-check.txt"
awk '/fn is_reserved/,/^}/' compiler/emit.ache | grep -o '"[a-z_][a-z_0-9]*"' | tr -d '"' | sort > "$T/ache-names-emit.txt"
diff "$T/ache-names-seed.txt" "$T/ache-names-check.txt" || { echo "FAIL builtin names drift: seed vs check.ache"; exit 1; }
diff "$T/ache-names-seed.txt" "$T/ache-names-emit.txt" || { echo "FAIL builtin names drift: seed vs emit.ache"; exit 1; }
[ -z "$(uniq -d "$T/ache-names-seed.txt")" ] || { echo "FAIL duplicate builtin name"; exit 1; }
# Same drift guard for the global-initializer walk depth limit, which
# is also written three times (seed, check.ache, emit.ache): a long
# call chain from a global initializer must hit the same limit in all
# three, or emit rejects programs check accepts.
for f in seed/ache.c compiler/check.ache compiler/emit.ache; do
    grep -Eo 'init_depth > [0-9]+' "$f"
done > "$T/ache-init-depth.txt"
[ "$(sort -u "$T/ache-init-depth.txt" | wc -l)" -eq 1 ] && [ "$(wc -l < "$T/ache-init-depth.txt")" -eq 3 ] || { echo "FAIL init_depth limit drift"; cat "$T/ache-init-depth.txt"; exit 1; }
# examples/vision/hello.ache is the not-yet-runnable vision
# program (http/json modules, ?. and lambdas do not exist yet);
# it carries lex/parse golden coverage only and must stay out of
# the runnable examples set. examples/hello.ache actually runs
# and is asserted below with the other runnable examples.
"$SEED" lex examples/vision/hello.ache | diff - tests/vision-hello.tokens
# the product lexer reads by looping: a pipe has no seekable
# size (ftell -1 used to become malloc(0) + SIZE_MAX fread), a
# directory is a read error, and a NUL byte is rejected
rm -f "$T/ache-lexfifo"; mkfifo "$T/ache-lexfifo"
printf 'fn main() { print(1) }\n' > "$T/ache-lexfifo" &
"$SEED" lex "$T/ache-lexfifo" > "$T/ache-lex-pipe.tokens"
grep -q '^EOF ' "$T/ache-lex-pipe.tokens" || { echo "FAIL ache lex pipe"; exit 1; }
rc=0; "$SEED" lex examples > /dev/null 2>&1 || rc=$?
[ $rc -eq 2 ] || { echo "FAIL ache lex directory rc=$rc"; exit 1; }
printf 'fn main() {}\0garbage\n' > "$T/ache-lexnul.ache"
rc=0; "$SEED" lex "$T/ache-lexnul.ache" > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL ache lex NUL rc=$rc"; exit 1; }
"$SEED" parse examples/vision/hello.ache | diff - tests/vision-hello.ast
expect_fail 1 "vision hello accepted as runnable" "$SEED" check examples/vision/hello.ache 2>/dev/null
"$SEED" parse examples/types.ache | diff - tests/types.ast
"$SEED" parse examples/match.ache | diff - tests/match.ast
printf 'let x = "unterminated\n' > "$T/ache-bad.ache"
expect_fail 1 "bad string" "$SEED" lex "$T/ache-bad.ache" 2>/dev/null
printf 'fn main( { }\n' > "$T/ache-bad3.ache"
expect_fail 1 "bad syntax" "$SEED" parse "$T/ache-bad3.ache" 2>/dev/null
"$SEED" emit-c examples/hello.ache > "$T/ache-hello-ex.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-hello-ex" "$T/ache-hello-ex.c"
"$T/ache-hello-ex" | diff - tests/hello.expected
"$SEED" emit-c examples/fib.ache > "$T/ache-fib.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-fib" "$T/ache-fib.c"
"$T/ache-fib" | diff - tests/fib.expected
"$SEED" emit-c examples/arrays.ache > "$T/ache-arrays.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-arrays" "$T/ache-arrays.c"
"$T/ache-arrays" | diff - tests/arrays.expected
"$SEED" emit-c examples/structs.ache > "$T/ache-structs.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-structs" "$T/ache-structs.c"
"$T/ache-structs" | diff - tests/structs.expected
"$SEED" emit-c examples/io.ache > "$T/ache-io.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-io" "$T/ache-io.c"
(cd "$T" && "$T/ache-io") 2>/dev/null | diff - tests/io.expected
"$SEED" emit-c examples/maps.ache > "$T/ache-maps.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-maps" "$T/ache-maps.c"
"$T/ache-maps" | diff - tests/maps.expected
"$SEED" emit-c examples/globals.ache > "$T/ache-globals.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-globals" "$T/ache-globals.c"
"$T/ache-globals" | diff - tests/globals.expected
"$SEED" emit-c examples/strings.ache > "$T/ache-strings.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-strings" "$T/ache-strings.c"
"$T/ache-strings" | diff - tests/strings.expected
"$SEED" emit-c examples/enums.ache > "$T/ache-enums.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-enums" "$T/ache-enums.c"
"$T/ache-enums" | diff - tests/enums.expected
"$SEED" emit-c examples/match.ache > "$T/ache-match.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-match" "$T/ache-match.c"
"$T/ache-match" | diff - tests/match.expected
"$SEED" emit-c examples/types.ache > "$T/ache-types.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-types" "$T/ache-types.c"
"$T/ache-types" | diff - tests/types.expected
"$SEED" pack examples/fib.ache "$T/ache-fib.acheb" > /dev/null
"$SEED" info "$T/ache-fib.acheb" > /dev/null
"$SEED" dump "$T/ache-fib.acheb" > "$T/ache-dump.txt"
"$SEED" parse examples/fib.ache | diff - "$T/ache-dump.txt"
cp "$T/ache-fib.acheb" "$T/ache-renamed.txt"
"$SEED" info "$T/ache-renamed.txt" > /dev/null
cp examples/fib.ache "$T/ache-fake.acheb"
expect_fail 1 "text accepted as module" "$SEED" info "$T/ache-fake.acheb" 2>/dev/null
# the meta hash is standard FNV-1a 64, so outside tools can verify it:
# fnv1a64("fn main() { print(1) }\n") = 04b8b83fb22573fe
printf 'fn main() { print(1) }\n' > "$T/ache-fnv.ache"
"$SEED" pack "$T/ache-fnv.ache" "$T/ache-fnv.acheb" > /dev/null
"$SEED" info "$T/ache-fnv.acheb" | grep -q "source fnv1a64: 04b8b83fb22573fe" || { echo "FAIL meta hash is not standard FNV-1a"; exit 1; }
"$SEED" info "$T/ache-fnv.acheb" | grep -q "^  module version: 5$" || { echo "FAIL info module version"; exit 1; }
# a string table past one arena chunk: loading must not move earlier
# allocations out from under the pointers already handed out
{ printf 'fn main() { let a = "'; head -c 70000 /dev/zero | tr '\0' x; printf '"; let b = "tail"; print(len(a) + len(b)) }\n'; } > "$T/ache-bigstr.ache"
"$SEED" pack "$T/ache-bigstr.ache" "$T/ache-bigstr.acheb" > /dev/null
"$SEED" info "$T/ache-bigstr.acheb" > /dev/null
"$SEED" dump "$T/ache-bigstr.acheb" > "$T/ache-bigstr.dump"
"$SEED" parse "$T/ache-bigstr.ache" | diff - "$T/ache-bigstr.dump"
# corrupt modules fail cleanly with exit 1, never crash: section
# lengths that wrap past 2^64, a section count aliasing through
# 32 bits, and a varint with bits beyond 64
printf '\211\101\103\110\105\015\012\032\004\000\002\001\340\377\377\377\377\377\377\377\377\001\000\000\000\000\003\040\000\000\000\000' > "$T/ache-wrap.acheb"
rc=0; "$SEED" info "$T/ache-wrap.acheb" 2>/dev/null || rc=$?
[ $rc -eq 1 ] || { echo "FAIL wrap section info rc=$rc"; exit 1; }
rc=0; "$SEED" dump "$T/ache-wrap.acheb" 2>/dev/null || rc=$?
[ $rc -eq 1 ] || { echo "FAIL wrap section dump rc=$rc"; exit 1; }
printf '\211\101\103\110\105\015\012\032\004\000\201\200\200\200\020\000' > "$T/ache-nsecalias.acheb"
rc=0; "$SEED" info "$T/ache-nsecalias.acheb" 2>/dev/null || rc=$?
[ $rc -eq 1 ] || { echo "FAIL nsec alias rc=$rc"; exit 1; }
printf '\211\101\103\110\105\015\012\032\004\000\001\001\377\377\377\377\377\377\377\377\377\177\000\000\000\000' > "$T/ache-varintovf.acheb"
rc=0; "$SEED" info "$T/ache-varintovf.acheb" 2>/dev/null || rc=$?
[ $rc -eq 1 ] || { echo "FAIL varint overflow rc=$rc"; exit 1; }
# canonical form + diagnostics: a flipped section type byte (not
# CRC-covered) and a CRC mismatch both fail with exit 1, empty
# stdout, and a stderr diagnostic, for info exactly as for dump
cp "$T/ache-fib.acheb" "$T/ache-typeflip.acheb"
printf '\003' | dd of="$T/ache-typeflip.acheb" bs=1 seek=11 conv=notrunc 2>/dev/null
cp "$T/ache-fib.acheb" "$T/ache-crcflip.acheb"
printf '\377' | dd of="$T/ache-crcflip.acheb" bs=1 seek=$(($(wc -c < "$T/ache-crcflip.acheb") - 1)) conv=notrunc 2>/dev/null
for f in "$T/ache-typeflip.acheb" "$T/ache-crcflip.acheb"; do
    for cmd in info dump; do
        rc=0; "$SEED" "$cmd" "$f" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
        [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && [ -s "$T/ache-corrupt.err" ] || { echo "FAIL corrupt module $cmd $f rc=$rc"; exit 1; }
    done
done
# CRC-correct but semantically corrupt modules: a bad AST node
# kind (250) and a meta node count (999) that disagrees with the
# tree (1 node) must fail for info exactly as for dump, with the
# specific diagnostic (not a CRC error). Tiny hand-built modules:
# strings=[00], one AST node, meta=hash0+count, CRCs precomputed
# into the section table.
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\006\334\233\313\005\003\011\070\044\016\221\000\372\000\000\000\000\000\000\000\000\000\000\000\000\000\001' > "$T/ache-badkind.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\006\361\254\274\010\003\012\376\230\321\154\000\000\000\001\001\000\000\000\000\000\000\000\000\000\000\347\007' > "$T/ache-badcount.acheb"
for cmd in info dump; do
    rc=0; "$SEED" $cmd "$T/ache-badkind.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
    [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "bad node kind 250" "$T/ache-corrupt.err" || { echo "FAIL bad node kind $cmd rc=$rc"; exit 1; }
    rc=0; "$SEED" $cmd "$T/ache-badcount.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
    [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "node count mismatch" "$T/ache-corrupt.err" || { echo "FAIL node count $cmd rc=$rc"; exit 1; }
done
# the string table is validated before it is copied: pack interns
# node text, so entries are non-empty and unique, and a count the
# section is too short to hold is corrupt however good the CRCs are
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\200\002\345\156\001\006\260\235\247\021\003\011\070\044\016\221\002\001\141\001\141\000\000\001\001\001\000\000\000\000\000\000\000\000\000\001' > "$T/ache-dupstr.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\201\052\074\140\001\006\163\316\212\072\003\011\070\044\016\221\002\000\002\141\142\000\000\001\001\002\000\000\000\000\000\000\000\000\000\001' > "$T/ache-emptystr.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\003\014\136\151\151\001\006\361\254\274\010\003\011\070\044\016\221\300\204\075\000\000\001\001\000\000\000\000\000\000\000\000\000\000\001' > "$T/ache-shortstrs.acheb"
for cmd in info dump; do
    rc=0; "$SEED" $cmd "$T/ache-dupstr.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
    [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "duplicate string" "$T/ache-corrupt.err" || { echo "FAIL duplicate string $cmd rc=$rc"; exit 1; }
    rc=0; "$SEED" $cmd "$T/ache-emptystr.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
    [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "empty string" "$T/ache-corrupt.err" || { echo "FAIL empty string $cmd rc=$rc"; exit 1; }
    rc=0; "$SEED" $cmd "$T/ache-shortstrs.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
    [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "too short for its count" "$T/ache-corrupt.err" || { echo "FAIL short string table $cmd rc=$rc"; exit 1; }
done
# node fields are range-checked, not truncated into the int
# fields they are read back into: the root is a program, the
# flag is a mut bit set only on a let, positions are 1-based
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\006\124\177\340\303\003\011\070\044\016\221\000\001\000\001\001\000\000\000\000\000\000\000\000\000\000\001' > "$T/ache-rootkind.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\012\031\211\334\231\003\011\070\044\016\221\000\000\200\200\200\200\020\001\001\000\000\000\000\000\000\000\000\000\000\001' > "$T/ache-bigflag.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\006\101\205\334\065\003\011\070\044\016\221\000\000\001\001\001\000\000\000\000\000\000\000\000\000\000\001' > "$T/ache-letflag.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\006\243\241\302\261\003\011\070\044\016\221\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\001' > "$T/ache-zeroline.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\012\274\236\052\306\003\011\070\044\016\221\000\000\000\200\200\200\200\020\001\000\000\000\000\000\000\000\000\000\000\001' > "$T/ache-bigline.acheb"
for cmd in info dump; do
    rc=0; "$SEED" $cmd "$T/ache-rootkind.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
    [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "root node is not a program" "$T/ache-corrupt.err" || { echo "FAIL rootkind $cmd rc=$rc"; exit 1; }
    rc=0; "$SEED" $cmd "$T/ache-bigflag.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
    [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "bad node flag" "$T/ache-corrupt.err" || { echo "FAIL bigflag $cmd rc=$rc"; exit 1; }
    rc=0; "$SEED" $cmd "$T/ache-letflag.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
    [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "bad node flag" "$T/ache-corrupt.err" || { echo "FAIL letflag $cmd rc=$rc"; exit 1; }
    rc=0; "$SEED" $cmd "$T/ache-zeroline.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
    [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "node position out of range" "$T/ache-corrupt.err" || { echo "FAIL zeroline $cmd rc=$rc"; exit 1; }
    rc=0; "$SEED" $cmd "$T/ache-bigline.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
    [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "node position out of range" "$T/ache-corrupt.err" || { echo "FAIL bigline $cmd rc=$rc"; exit 1; }
done
# string ids appear in first-appearance order and every table
# entry is referenced: pack collects the table from the tree,
# so a jump ahead or a leftover entry is not its output
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\072\123\354\367\001\006\163\316\212\072\003\011\070\044\016\221\002\001\141\001\142\000\000\001\001\002\000\000\000\000\000\000\000\000\000\001' > "$T/ache-strorder.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\072\123\354\367\001\022\165\300\242\111\003\011\024\105\000\177\002\001\141\001\142\000\000\001\001\000\001\005\000\001\001\001\001\022\000\001\001\001\000\000\000\000\000\000\000\000\000\003' > "$T/ache-unrefstr.acheb"
for cmd in info dump; do
    rc=0; "$SEED" $cmd "$T/ache-strorder.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
    [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "out of first-appearance order" "$T/ache-corrupt.err" || { echo "FAIL strorder $cmd rc=$rc"; exit 1; }
    rc=0; "$SEED" $cmd "$T/ache-unrefstr.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
    [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "unreferenced string" "$T/ache-corrupt.err" || { echo "FAIL unrefstr $cmd rc=$rc"; exit 1; }
done
# text presence is fixed by node kind: a program root carrying
# text and an ident without any are not trees pack could write
printf '\211\101\103\110\105\015\012\032\005\000\003\002\003\152\173\106\271\001\006\260\235\247\021\003\011\070\044\016\221\001\001\170\000\000\001\001\001\000\000\000\000\000\000\000\000\000\001' > "$T/ache-roottext.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\014\144\034\173\322\003\011\202\165\007\010\000\000\000\001\001\000\001\022\000\001\001\000\000\000\000\000\000\000\000\000\000\002' > "$T/ache-notext.acheb"
for cmd in info dump; do
    rc=0; "$SEED" $cmd "$T/ache-roottext.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
    [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "bad node text (program)" "$T/ache-corrupt.err" || { echo "FAIL roottext $cmd rc=$rc"; exit 1; }
    rc=0; "$SEED" $cmd "$T/ache-notext.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
    [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "bad node text (ident)" "$T/ache-corrupt.err" || { echo "FAIL notext $cmd rc=$rc"; exit 1; }
done
# fixed-text kinds carry only the spellings the parser produces:
# a bool reading "yes", a nil or try with other text, and bin/un
# operators outside the grammar are not pack output
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\370\235\121\143\001\014\063\157\361\120\003\011\202\165\007\010\001\003\171\145\163\000\000\001\001\000\001\026\000\001\001\001\000\000\000\000\000\000\000\000\000\002' > "$T/ache-boolyes.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\003\152\173\106\271\001\014\226\274\255\233\003\011\202\165\007\010\001\001\170\000\000\001\001\000\001\027\000\001\001\001\000\000\000\000\000\000\000\000\000\002' > "$T/ache-nilx.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\003\152\173\106\271\001\014\056\214\250\206\003\011\202\165\007\010\001\001\170\000\000\001\001\000\001\020\000\001\001\001\000\000\000\000\000\000\000\000\000\002' > "$T/ache-tryx.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\004\202\142\331\034\001\014\305\357\164\277\003\011\202\165\007\010\001\002\100\100\000\000\001\001\000\001\016\000\001\001\001\000\000\000\000\000\000\000\000\000\002' > "$T/ache-binop.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\003\364\303\104\221\001\014\140\074\050\164\003\011\202\165\007\010\001\001\100\000\000\001\001\000\001\017\000\001\001\001\000\000\000\000\000\000\000\000\000\002' > "$T/ache-unop.acheb"
for spec in "boolyes bool" "nilx nil" "tryx try" "binop bin" "unop un"; do
    set -- $spec
    for cmd in info dump; do
        rc=0; "$SEED" $cmd "$T/ache-$1.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
        [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "bad node text ($2)" "$T/ache-corrupt.err" || { echo "FAIL $1 $cmd rc=$rc"; exit 1; }
    done
done
# no string table entry contains a NUL byte: the lexer rejects
# NUL anywhere in source, so pack never interns one
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\040\320\136\003\001\014\235\035\145\326\003\011\202\165\007\010\001\003\141\000\142\000\000\001\001\000\001\025\000\001\001\001\000\000\000\000\000\000\000\000\000\002' > "$T/ache-nulstr.acheb"
for cmd in info dump; do
    rc=0; "$SEED" $cmd "$T/ache-nulstr.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
    [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "NUL byte in string table" "$T/ache-corrupt.err" || { echo "FAIL nulstr $cmd rc=$rc"; exit 1; }
done
# only the root is a program node: a nested program child is not
# a tree pack could write
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\014\364\277\145\234\003\011\202\165\007\010\000\000\000\001\001\000\001\000\000\001\001\000\000\000\000\000\000\000\000\000\000\002' > "$T/ache-nestedprog.acheb"
for cmd in info dump; do
    rc=0; "$SEED" $cmd "$T/ache-nestedprog.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
    [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "nested program node" "$T/ache-corrupt.err" || { echo "FAIL nestedprog $cmd rc=$rc"; exit 1; }
done
# child count and child kinds are fixed by the grammar: a bin
# with no operands, a fn with no body, a let with two
# initializers, a block at program level, a use of a literal,
# and a leaf carrying a child are not trees pack could write
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\361\062\033\353\001\022\126\121\233\026\003\011\024\105\000\177\002\001\170\001\053\000\000\001\001\000\001\005\000\001\001\001\001\016\000\001\001\002\000\000\000\000\000\000\000\000\000\003' > "$T/ache-binshape.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\006\276\306\162\021\001\014\276\057\266\310\003\011\202\165\007\010\001\004\155\141\151\156\000\000\001\001\000\001\002\000\001\001\001\000\000\000\000\000\000\000\000\000\002' > "$T/ache-fnshape.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\007\113\065\243\342\001\030\055\273\340\044\003\011\267\320\144\341\003\001\170\001\061\001\062\000\000\001\001\000\001\005\000\001\001\001\002\023\000\001\001\002\000\023\000\001\001\003\000\000\000\000\000\000\000\000\000\004' > "$T/ache-letshape.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\001\215\357\002\322\001\014\342\375\364\007\003\011\202\165\007\010\000\000\000\001\001\000\001\004\000\001\001\000\000\000\000\000\000\000\000\000\000\002' > "$T/ache-progshape.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\003\136\202\106\266\001\022\061\050\122\115\003\011\024\105\000\177\001\001\061\000\000\001\001\000\001\001\000\001\001\000\001\023\000\001\001\001\000\000\000\000\000\000\000\000\000\003' > "$T/ache-useshape.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\007\123\255\255\003\001\030\362\017\001\364\003\011\267\320\144\341\003\001\170\001\061\001\171\000\000\001\001\000\001\005\000\001\001\001\001\023\000\001\001\002\001\022\000\001\001\003\000\000\000\000\000\000\000\000\000\004' > "$T/ache-intshape.acheb"
for spec in "binshape bin" "fnshape fn" "letshape let" "progshape program" "useshape use" "intshape int"; do
    set -- $spec
    for cmd in info dump; do
        rc=0; "$SEED" $cmd "$T/ache-$1.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
        [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "bad node shape ($2)" "$T/ache-corrupt.err" || { echo "FAIL $1 $cmd rc=$rc"; exit 1; }
    done
done
# name texts are identifiers the lexer could have produced,
# never keywords; the param reading "->" is only the fn
# return-type marker, just before the body, carrying its type:
# a fn named "ab d" or "else", a struct field named "->", an
# early "->" param, and a "->" with no type are not pack output
printf '\211\101\103\110\105\015\012\032\005\000\003\002\006\015\332\214\230\001\022\075\371\256\361\003\011\024\105\000\177\001\004\141\142\040\144\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\000\000\000\000\000\000\000\000\000\003' > "$T/ache-badname.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\006\121\136\341\373\001\022\075\371\256\361\003\011\024\105\000\177\001\004\145\154\163\145\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\000\000\000\000\000\000\000\000\000\003' > "$T/ache-kwname.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\012\170\236\166\017\001\030\034\307\103\312\003\011\267\320\144\341\003\001\123\002\055\076\003\151\156\164\000\000\001\001\000\001\031\000\001\001\001\001\003\000\001\001\002\001\022\000\001\001\003\000\000\000\000\000\000\000\000\000\004' > "$T/ache-arrowstruct.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\017\311\201\067\063\001\044\341\247\356\027\003\011\233\261\152\017\004\004\155\141\151\156\002\055\076\003\151\156\164\001\170\000\000\001\001\000\001\002\000\001\001\001\003\003\000\001\001\002\001\022\000\001\001\003\000\003\000\001\001\004\000\004\000\001\001\000\000\000\000\000\000\000\000\000\000\006' > "$T/ache-arrowearly.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\011\056\305\150\310\001\030\125\075\050\374\003\011\267\320\144\341\002\004\155\141\151\156\002\055\076\000\000\001\001\000\001\002\000\001\001\001\002\003\000\001\001\002\000\004\000\001\001\000\000\000\000\000\000\000\000\000\000\004' > "$T/ache-arrownotype.acheb"
for spec in "badname bad node text (fn)" "kwname bad node text (fn)" "arrowstruct bad node shape (struct)" "arrowearly bad node shape (fn)" "arrownotype bad node shape (fn)"; do
    set -- $spec; name=$1; shift
    for cmd in info dump; do
        rc=0; "$SEED" $cmd "$T/ache-$name.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
        [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -qF "$*" "$T/ache-corrupt.err" || { echo "FAIL $name $cmd rc=$rc"; exit 1; }
    done
done
# literal texts are the lexer's token spellings: an int reading
# "abc" or "0x_" (no hex digit), a float reading "1" or "1e+",
# and a string without quotes or ending in an escaped quote are
# not pack output; real hex/underscore/float/escape spellings are
printf '\211\101\103\110\105\015\012\032\005\000\003\002\012\374\273\225\015\001\036\037\037\244\122\003\011\041\340\143\226\002\004\155\141\151\156\003\141\142\143\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\023\000\001\001\002\000\000\000\000\000\000\000\000\000\005' > "$T/ache-intabc.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\012\047\171\251\377\001\036\037\037\244\122\003\011\041\340\143\226\002\004\155\141\151\156\003\060\170\137\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\023\000\001\001\002\000\000\000\000\000\000\000\000\000\005' > "$T/ache-inthexempty.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\010\246\321\322\217\001\036\247\057\241\117\003\011\041\340\143\226\002\004\155\141\151\156\001\061\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\024\000\001\001\002\000\000\000\000\000\000\000\000\000\005' > "$T/ache-floatint.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\012\051\312\157\126\001\036\247\057\241\117\003\011\041\340\143\226\002\004\155\141\151\156\003\061\145\053\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\024\000\001\001\002\000\000\000\000\000\000\000\000\000\005' > "$T/ache-floatexpempty.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\017\257\076\126\153\001\036\002\374\375\204\003\011\041\340\143\226\002\004\155\141\151\156\010\156\157\161\165\157\164\145\163\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\025\000\001\001\002\000\000\000\000\000\000\000\000\000\005' > "$T/ache-strnoq.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\012\036\342\127\077\001\036\002\374\375\204\003\011\041\340\143\226\002\004\155\141\151\156\003\042\134\042\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\025\000\001\001\002\000\000\000\000\000\000\000\000\000\005' > "$T/ache-strunterm.acheb"
for spec in "intabc int" "inthexempty int" "floatint float" "floatexpempty float" "strnoq string" "strunterm string"; do
    set -- $spec
    for cmd in info dump; do
        rc=0; "$SEED" $cmd "$T/ache-$1.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
        [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "bad node text ($2)" "$T/ache-corrupt.err" || { echo "FAIL $1 $cmd rc=$rc"; exit 1; }
    done
done
# literal values fit the checker's range too: an int past
# INT64_MAX (bare 2^63 included; only a unary minus may carry
# that magnitude), a hex int past it, and floats overflowing
# to inf or underflowing a nonzero literal to zero are not
# pack output either
printf '\211\101\103\110\105\015\012\032\005\000\003\002\040\205\255\012\253\001\052\246\100\132\273\003\011\326\010\152\023\003\004\155\141\151\156\005\160\162\151\156\164\023\071\071\071\071\071\071\071\071\071\071\071\071\071\071\071\071\071\071\071\000\000\001\001\000\001\002\000\001\010\001\001\004\000\001\015\000\001\012\000\001\015\000\001\013\000\001\023\000\002\022\000\001\022\002\000\023\000\001\046\003\000\325\227\256\002\110\077\031\265\007' > "$T/ache-intbig.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\040\375\077\134\233\001\052\246\100\132\273\003\011\326\010\152\023\003\004\155\141\151\156\005\160\162\151\156\164\023\071\062\062\063\063\067\062\060\063\066\070\065\064\067\067\065\070\060\070\000\000\001\001\000\001\002\000\001\010\001\001\004\000\001\015\000\001\012\000\001\015\000\001\013\000\001\023\000\002\022\000\001\022\002\000\023\000\001\046\003\000\325\227\256\002\110\077\031\265\007' > "$T/ache-intminbare.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\037\232\321\030\216\001\052\377\376\034\271\003\011\357\155\046\035\003\004\155\141\151\156\005\160\162\151\156\164\022\060\170\146\146\146\146\146\146\146\146\146\146\146\146\146\146\146\146\000\000\001\001\000\001\002\000\001\010\001\001\004\000\001\015\000\001\012\000\001\015\000\001\013\000\001\023\000\002\022\000\001\022\002\000\023\000\001\045\003\000\026\311\343\373\125\200\261\164\007' > "$T/ache-hexbig.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\024\004\365\126\343\001\052\352\154\056\213\003\011\214\211\231\274\003\004\155\141\151\156\005\160\162\151\156\164\007\071\056\065\145\063\060\070\000\000\001\001\000\001\002\000\001\010\001\001\004\000\001\015\000\001\012\000\001\015\000\001\013\000\001\023\000\002\022\000\001\022\002\000\024\000\001\032\003\000\373\264\247\060\377\301\154\076\007' > "$T/ache-floatinf.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\025\057\276\111\132\001\052\335\006\354\212\003\011\135\204\247\041\003\004\155\141\151\156\005\160\162\151\156\164\010\061\056\065\145\055\063\071\070\000\000\001\001\000\001\002\000\001\010\001\001\004\000\001\015\000\001\012\000\001\015\000\001\013\000\001\023\000\002\022\000\001\022\002\000\024\000\001\033\003\000\112\375\327\327\210\074\073\163\007' > "$T/ache-floatzero.acheb"
for spec in "intbig int" "intminbare int" "hexbig int" "floatinf float" "floatzero float"; do
    set -- $spec
    for cmd in info dump; do
        rc=0; "$SEED" $cmd "$T/ache-$1.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
        [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "bad node text ($2)" "$T/ache-corrupt.err" || { echo "FAIL $1 $cmd rc=$rc"; exit 1; }
    done
done
printf 'fn main() { print(-9223372036854775808) }\n' > "$T/ache-intmin.ache"
"$SEED" pack "$T/ache-intmin.ache" "$T/ache-intmin.acheb" > /dev/null
"$SEED" info "$T/ache-intmin.acheb" > /dev/null
printf 'fn main() { print(0x1F + 1_000) print(1.5e3) print("a\\nb") }\n' > "$T/ache-lits.ache"
"$SEED" pack "$T/ache-lits.ache" "$T/ache-lits.acheb" > /dev/null
"$SEED" info "$T/ache-lits.acheb" > /dev/null
# a struct field always carries its type ident (enum variants
# and fn params may have none): a field param with no type
# child is not a tree pack could write
printf '\211\101\103\110\105\015\012\032\005\000\003\002\005\276\233\141\055\001\022\365\342\027\243\003\011\024\105\000\177\002\001\123\001\170\000\000\001\001\000\001\031\000\001\001\001\001\003\000\001\001\002\000\000\000\000\000\000\000\000\000\003' > "$T/ache-structnotype.acheb"
for cmd in info dump; do
    rc=0; "$SEED" $cmd "$T/ache-structnotype.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
    [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "bad node shape (struct)" "$T/ache-corrupt.err" || { echo "FAIL structnotype $cmd rc=$rc"; exit 1; }
done
printf 'struct P { x: int }\nenum E { A, B(int) }\nfn f(a: int, b: int) -> int { return b }\nfn main() { print(f(1, 2)) }\n' > "$T/ache-shapes.ache"
"$SEED" pack "$T/ache-shapes.ache" "$T/ache-shapes.acheb" > /dev/null
"$SEED" info "$T/ache-shapes.acheb" > /dev/null
# "?." only ever sits inside a field node (a?.b): a bare try
# "?." as a let initializer is not pack output, while the
# field-wrapped form loads
printf '\211\101\103\110\105\015\012\032\005\000\003\002\010\140\354\136\151\001\030\002\335\237\203\003\011\267\320\144\341\003\001\170\002\077\056\001\141\000\000\001\001\000\001\005\000\001\001\001\001\020\000\001\001\002\001\022\000\001\001\003\000\000\000\000\000\000\000\000\000\004' > "$T/ache-trydotbare.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\012\175\103\021\242\001\036\224\064\045\140\003\011\041\340\143\226\004\001\170\001\142\002\077\056\001\141\000\000\001\001\000\001\005\000\001\001\001\001\014\000\001\001\002\001\020\000\001\001\003\001\022\000\001\001\004\000\000\000\000\000\000\000\000\000\005' > "$T/ache-trydotfield.acheb"
for cmd in info dump; do
    rc=0; "$SEED" $cmd "$T/ache-trydotbare.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
    [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "bad node shape (let)" "$T/ache-corrupt.err" || { echo "FAIL trydotbare $cmd rc=$rc"; exit 1; }
done
"$SEED" info "$T/ache-trydotfield.acheb" > /dev/null
# a range ".." is only ever a for iterable: a bare range as a
# let initializer and a range nested in another range's bound
# are not pack output, while the for form loads
printf '\211\101\103\110\105\015\012\032\005\000\003\002\017\267\366\277\144\001\052\226\072\376\213\003\011\015\201\155\170\005\004\155\141\151\156\001\170\002\056\056\001\061\001\063\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\005\000\001\001\002\001\016\000\001\001\003\002\023\000\001\001\004\000\023\000\001\001\005\000\000\000\000\000\000\000\000\000\007' > "$T/ache-rangelet.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\021\226\164\275\127\001\074\273\373\151\212\003\011\260\375\334\006\006\004\155\141\151\156\001\151\002\056\056\001\060\001\063\001\065\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\007\000\001\001\002\002\016\000\001\001\003\002\016\000\001\001\003\002\023\000\001\001\004\000\023\000\001\001\005\000\023\000\001\001\006\000\004\000\001\001\000\000\000\000\000\000\000\000\000\000\012' > "$T/ache-rangenested.acheb"
for cmd in info dump; do
    rc=0; "$SEED" $cmd "$T/ache-rangelet.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
    [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "bad node shape (let)" "$T/ache-corrupt.err" || { echo "FAIL rangelet $cmd rc=$rc"; exit 1; }
    rc=0; "$SEED" $cmd "$T/ache-rangenested.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
    [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "bad node shape (bin)" "$T/ache-corrupt.err" || { echo "FAIL rangenested $cmd rc=$rc"; exit 1; }
done
printf 'fn main() { for i in 0..3 { print(i) } }\n' > "$T/ache-rangefor.ache"
"$SEED" pack "$T/ache-rangefor.ache" "$T/ache-rangefor.acheb" > /dev/null
"$SEED" info "$T/ache-rangefor.acheb" > /dev/null
# an assignment target is an ident or a field/index chain rooted
# at one: 1 = 2 and f().x += 1 are not pack output, while a
# deep chain target loads
printf '\211\101\103\110\105\015\012\032\005\000\003\002\014\014\077\022\155\001\052\375\236\364\054\003\011\015\201\155\170\004\004\155\141\151\156\001\075\001\061\001\062\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\016\000\001\001\002\002\023\000\001\001\003\000\023\000\001\001\004\000\000\000\000\000\000\000\000\000\007' > "$T/ache-assignlit.acheb"
printf '\211\101\103\110\105\015\012\032\005\000\003\002\017\175\077\344\036\001\066\163\165\073\074\003\011\012\254\325\237\005\004\155\141\151\156\002\053\075\001\170\001\146\001\061\000\000\001\001\000\001\002\000\001\001\001\001\004\000\001\001\000\001\012\000\001\001\000\001\016\000\001\001\002\002\014\000\001\001\003\001\013\000\001\001\000\001\022\000\001\001\004\000\023\000\001\001\005\000\000\000\000\000\000\000\000\000\011' > "$T/ache-assigncallbase.acheb"
for cmd in info dump; do
    for f in assignlit assigncallbase; do
        rc=0; "$SEED" $cmd "$T/ache-$f.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
        [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "bad node shape (bin)" "$T/ache-corrupt.err" || { echo "FAIL $f $cmd rc=$rc"; exit 1; }
    done
done
printf 'struct P { x: int }\nstruct Q { p: P }\nfn main() { let mut a = Q(P(1)) a.p.x += 2 print(a.p.x) }\n' > "$T/ache-assignchain.ache"
"$SEED" pack "$T/ache-assignchain.ache" "$T/ache-assignchain.acheb" > /dev/null
"$SEED" info "$T/ache-assignchain.acheb" > /dev/null
# varints must be canonical (shortest form): a section count of 3
# spelled 0x83 0x00 is corrupt for info and dump alike
# rebuild with the extra byte inserted after the header
{ head -c 10 "$T/ache-fib.acheb"; printf '\203\000'; tail -c +12 "$T/ache-fib.acheb"; } > "$T/ache-padvarint.acheb"
for cmd in info dump; do
    rc=0; "$SEED" $cmd "$T/ache-padvarint.acheb" > "$T/ache-corrupt.out" 2> "$T/ache-corrupt.err" || rc=$?
    [ $rc -eq 1 ] && [ ! -s "$T/ache-corrupt.out" ] && grep -q "non-canonical varint" "$T/ache-corrupt.err" || { echo "FAIL padvarint $cmd rc=$rc"; exit 1; }
done
# many shallow unary ops must not trip the nesting limit
{ echo 'fn main() {'; i=0; while [ $i -lt 300 ]; do echo '    print(-1)'; i=$((i+1)); done; echo '}'; } > "$T/ache-unary.ache"
"$SEED" parse "$T/ache-unary.ache" > /dev/null
# compiler written in Ache: lexer and parser must match the seed exactly
# (the vision fixture is named explicitly: examples/*.ache is the
# runnable set and must not sweep it in, but its lex/parse
# differential coverage stays)
"$SEED" emit-c compiler/lex.ache > "$T/ache-lex.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-lex" "$T/ache-lex.c"
"$SEED" emit-c compiler/parse.ache > "$T/ache-parse.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-parse" "$T/ache-parse.c"
for f in examples/*.ache examples/vision/hello.ache compiler/*.ache; do
    "$SEED" lex "$f" > "$T/ache-seed.tokens"
    "$T/ache-lex" "$f" > "$T/ache-self.tokens"
    diff "$T/ache-seed.tokens" "$T/ache-self.tokens"
    "$SEED" parse "$f" > "$T/ache-seed.ast"
    "$T/ache-parse" "$f" > "$T/ache-self.ast"
    diff "$T/ache-seed.ast" "$T/ache-self.ast"
done
expect_fail 1 "ache parser accepted bad syntax" "$T/ache-parse" "$T/ache-bad3.ache" 2>/dev/null
printf 'fn main() { print("a\\"b\\\\c") }\n' > "$T/ache-esc.ache"
"$SEED" parse "$T/ache-esc.ache" > "$T/ache-seed.ast"
"$T/ache-parse" "$T/ache-esc.ache" > "$T/ache-self.ast"
diff "$T/ache-seed.ast" "$T/ache-self.ast"
# a raw newline inside a string is unterminated, in seed and Ache alike
printf 'fn main() { print("a\nb") }\n' > "$T/ache-rawnl.ache"
expect_fail 1 "ache parser accepted raw newline in string" "$T/ache-parse" "$T/ache-rawnl.ache" 2>/dev/null
expect_fail 1 "ache lexer accepted raw newline in string" "$T/ache-lex" "$T/ache-rawnl.ache" > /dev/null 2>&1
# only \n \t \r \\ \" are valid escapes: anything else is a lex error
# in seed and Ache alike, never passed through to the generated C
printf 'fn main() { print("a\\qb") }\n' > "$T/ache-badesc.ache"
expect_fail 1 "seed lexer accepted bad escape" "$SEED" lex "$T/ache-badesc.ache" > /dev/null 2>&1
expect_fail 1 "ache lexer accepted bad escape" "$T/ache-lex" "$T/ache-badesc.ache" > /dev/null 2>&1
expect_fail 1 "ache parser accepted bad escape" "$T/ache-parse" "$T/ache-badesc.ache" > /dev/null 2>&1
# a UTF-8 BOM is skipped, and characters outside the operator whitelist
# are lex errors: seed and Ache lexer agree on stdout, stderr and exit
printf '\357\273\277fn main() { print(1) }\n' > "$T/ache-bom.ache"
"$SEED" lex "$T/ache-bom.ache" > "$T/ache-seed.tokens"
"$T/ache-lex" "$T/ache-bom.ache" > "$T/ache-self.tokens"
diff "$T/ache-seed.tokens" "$T/ache-self.tokens"
for bad in '@' '$' '#' '`' '\\'; do
    printf 'fn main() { print(%s) }\n' "$bad" > "$T/ache-badchar.ache"
    se=0; "$SEED" lex "$T/ache-badchar.ache" > "$T/ache-seed.out" 2> "$T/ache-seed.err" || se=$?
    ee=0; "$T/ache-lex" "$T/ache-badchar.ache" > "$T/ache-self.out" 2> "$T/ache-self.err" || ee=$?
    [ $se -eq 1 ] && [ $ee -eq 1 ] || { echo "FAIL bad char exit: $bad ($se/$ee)"; exit 1; }
    [ ! -s "$T/ache-seed.out" ] && [ ! -s "$T/ache-self.out" ] || { echo "FAIL bad char stdout not empty: $bad"; exit 1; }
    diff "$T/ache-seed.err" "$T/ache-self.err"
done
# control bytes in source text are escaped at display time: a
# string literal can hold ESC/BEL/DEL, and lex/parse/dump output
# or a diagnostic quoting the token must not hand them raw to
# the terminal (OSC 52 clipboard writes included). Seed and
# Ache tools agree byte for byte; the string value is untouched.
printf 'fn main() { print("A\033]52;c;aGVsbG8=\007B\177C") }\n' > "$T/ache-ctrl.ache"
"$SEED" lex "$T/ache-ctrl.ache" > "$T/ache-seed.tokens"
"$T/ache-lex" "$T/ache-ctrl.ache" > "$T/ache-self.tokens"
diff "$T/ache-seed.tokens" "$T/ache-self.tokens"
grep -qF 'A\x1b]52;c;aGVsbG8=\x07B\x7fC' "$T/ache-seed.tokens" || { echo "FAIL lex control bytes not escaped"; exit 1; }
if grep -q "$(printf '\033')" "$T/ache-seed.tokens"; then echo "FAIL lex raw ESC"; exit 1; fi
"$SEED" parse "$T/ache-ctrl.ache" > "$T/ache-seed.ast"
"$T/ache-parse" "$T/ache-ctrl.ache" > "$T/ache-self.ast"
diff "$T/ache-seed.ast" "$T/ache-self.ast"
if grep -q "$(printf '\033')" "$T/ache-seed.ast"; then echo "FAIL parse raw ESC"; exit 1; fi
"$SEED" pack "$T/ache-ctrl.ache" "$T/ache-ctrl.acheb" > /dev/null
"$SEED" dump "$T/ache-ctrl.acheb" > "$T/ache-ctrl.dump"
diff "$T/ache-seed.ast" "$T/ache-ctrl.dump"
printf 'fn main("A\033[31m") { }\n' > "$T/ache-ctrl2.ache"
se=0; "$SEED" parse "$T/ache-ctrl2.ache" > /dev/null 2> "$T/ache-seed.err" || se=$?
ee=0; "$T/ache-parse" "$T/ache-ctrl2.ache" > /dev/null 2> "$T/ache-self.err" || ee=$?
[ $se -eq 1 ] && [ $ee -eq 1 ] || { echo "FAIL ctrl die exit ($se/$ee)"; exit 1; }
diff "$T/ache-seed.err" "$T/ache-self.err"
grep -qF 'A\x1b[31m' "$T/ache-seed.err" || { echo "FAIL die control bytes not escaped"; exit 1; }
printf 'fn main() { \033 }\n' > "$T/ache-ctrl3.ache"
se=0; "$SEED" lex "$T/ache-ctrl3.ache" > /dev/null 2> "$T/ache-seed.err" || se=$?
ee=0; "$T/ache-lex" "$T/ache-ctrl3.ache" > /dev/null 2> "$T/ache-self.err" || ee=$?
[ $se -eq 1 ] && [ $ee -eq 1 ] || { echo "FAIL ctrl bad char exit ($se/$ee)"; exit 1; }
diff "$T/ache-seed.err" "$T/ache-self.err"
grep -qF "unexpected character '\\x1b'" "$T/ache-seed.err" || { echo "FAIL unexpected char not escaped"; exit 1; }
printf 'fn main() { print("\\\033") }\n' > "$T/ache-ctrl4.ache"
se=0; "$SEED" lex "$T/ache-ctrl4.ache" > /dev/null 2> "$T/ache-seed.err" || se=$?
ee=0; "$T/ache-lex" "$T/ache-ctrl4.ache" > /dev/null 2> "$T/ache-self.err" || ee=$?
[ $se -eq 1 ] && [ $ee -eq 1 ] || { echo "FAIL ctrl bad escape exit ($se/$ee)"; exit 1; }
diff "$T/ache-seed.err" "$T/ache-self.err"
grep -qF "invalid escape sequence '\\\\x1b'" "$T/ache-seed.err" || grep -qF 'x1b' "$T/ache-seed.err" || { echo "FAIL invalid escape not escaped"; exit 1; }
# escaping must stay linear: a 200k literal (clean, and with one
# ESC near the end) lexes fast in the Ache tools too -- rebuilding
# the displayed text byte by byte used to copy the whole prefix
# every step and OOM on exactly this shape
awk 'BEGIN { printf "fn main() { print(\""; for (i = 0; i < 200000; i++) printf "a"; printf "\") }\n" }' > "$T/ache-longlit.ache"
"$SEED" lex "$T/ache-longlit.ache" > "$T/ache-seed.tokens"
$TO "$T/ache-lex" "$T/ache-longlit.ache" > "$T/ache-self.tokens"
diff "$T/ache-seed.tokens" "$T/ache-self.tokens"
awk 'BEGIN { printf "fn main() { print(\""; for (i = 0; i < 200000; i++) printf "a"; printf "\033b\") }\n" }' > "$T/ache-longlit.ache"
"$SEED" lex "$T/ache-longlit.ache" > "$T/ache-seed.tokens"
$TO "$T/ache-lex" "$T/ache-longlit.ache" > "$T/ache-self.tokens"
diff "$T/ache-seed.tokens" "$T/ache-self.tokens"
grep -qF '\x1bb' "$T/ache-self.tokens" || { echo "FAIL long literal ESC not escaped"; exit 1; }
# a NUL byte anywhere (comment, string, identifier) is a lex error,
# never silent truncation: read_file must fail like the seed lexer
for nulsrc in '// hi\0there\nfn main() {}\n' \
              'fn main() { print("a\0b") }\n' \
              'fn ma\0in() {}\n'; do
    printf "$nulsrc" > "$T/ache-nul.ache"
    se=0; "$SEED" lex "$T/ache-nul.ache" > "$T/ache-seed.out" 2> "$T/ache-seed.err" || se=$?
    ee=0; "$T/ache-lex" "$T/ache-nul.ache" > "$T/ache-self.out" 2> "$T/ache-self.err" || ee=$?
    [ $se -eq 1 ] && [ $ee -eq 1 ] || { echo "FAIL NUL exit ($se/$ee)"; exit 1; }
    [ ! -s "$T/ache-seed.out" ] && [ ! -s "$T/ache-self.out" ] || { echo "FAIL NUL stdout not empty"; exit 1; }
    diff "$T/ache-seed.err" "$T/ache-self.err"
done
# read_file on a NUL-bearing data file names the file, not "source"
printf 'a\0b' > "$T/ache-nuldata.bin"
printf 'fn main() { print(read_file("'"$T"'/ache-nuldata.bin")) }\n' > "$T/ache-nuldata.ache"
"$SEED" emit-c "$T/ache-nuldata.ache" > "$T/ache-nuldata.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-nuldata" "$T/ache-nuldata.c"
err=$("$T/ache-nuldata" 2>&1 >/dev/null) || true
[ "$err" = "error: NUL byte in $T/ache-nuldata.bin" ] || { echo "FAIL read_file NUL message: $err"; exit 1; }
printf 'fn main() { print("a\\tb\\rc") }\n' > "$T/ache-escapes.ache"
"$SEED" emit-c "$T/ache-escapes.ache" > "$T/ache-escapes.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-escapes" "$T/ache-escapes.c"
[ "$("$T/ache-escapes" | od -An -c | tr -d ' \n')" = 'a\tb\rc\n' ] || { echo "FAIL tab/cr escapes"; exit 1; }
# check command: accepts runnable programs, rejects name errors
for f in examples/arrays.ache examples/enums.ache examples/fib.ache \
         examples/globals.ache examples/hello.ache examples/io.ache \
         examples/maps.ache \
         examples/match.ache examples/strings.ache examples/structs.ache \
         examples/types.ache \
         compiler/lex.ache compiler/parse.ache; do
    "$SEED" check "$f" > /dev/null
done
printf 'fn main() { print(nope) }\n' > "$T/ache-undef.ache"
expect_fail 1 "undefined name accepted" "$SEED" check "$T/ache-undef.ache" 2>/dev/null
printf 'fn main() { let x = 1\n x = 2 }\n' > "$T/ache-immut.ache"
expect_fail 1 "immutable assignment accepted" "$SEED" check "$T/ache-immut.ache" 2>/dev/null
# checker written in Ache must match the seed check command exactly:
# stdout, stderr and exit code, on every source file and on bad programs
"$SEED" emit-c compiler/check.ache > "$T/ache-check.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-check" "$T/ache-check.c"
check_diff() {
    se=0; $TO "$SEED" check "$1" > "$T/ache-seed.out" 2> "$T/ache-seed.err" || se=$?
    ee=0; $TO "$T/ache-check" "$1" > "$T/ache-self.out" 2> "$T/ache-self.err" || ee=$?
    if [ $se -ne $ee ]; then echo "FAIL check exit differs: $1"; exit 1; fi
    # Equal is not enough: both sides crashing, hanging or missing
    # identically must not pass. Fixtures exist, so 2 (usage/IO) is
    # a harness error here too; only 0 (accept) and 1 (reject) pass.
    [ $se -le 1 ] || { echo "FAIL check exit not clean: $1 (rc=$se)"; exit 1; }
    diff "$T/ache-seed.out" "$T/ache-self.out"
    diff "$T/ache-seed.err" "$T/ache-self.err"
}
for f in examples/*.ache examples/vision/hello.ache compiler/*.ache; do check_diff "$f"; done
# diverging bodies satisfy definite return: while-true with no
# escaping break, exit(...), and an if whose taken branch returns
printf 'fn f() -> int { while true { return 1 } } fn main() { print(f()) }\n' > "$T/ache-div1.ache"
printf 'fn f() -> int { exit(1) } fn main() { print(f()) }\n' > "$T/ache-div2.ache"
printf 'fn f() -> int { if true { return 1 } } fn main() { print(f()) }\n' > "$T/ache-div3.ache"
printf 'fn f() -> int { if false { print(1) } else { return 2 } } fn main() { print(f()) }\n' > "$T/ache-div4.ache"
printf 'fn f() -> int { while true { for i in 0..3 { break } return 1 } } fn main() { print(f()) }\n' > "$T/ache-div5.ache"
printf 'fn f() -> int { while true { break } } fn main() { print(f()) }\n' > "$T/ache-div6.ache"
printf 'fn f() -> int { if false { return 1 } } fn main() { print(f()) }\n' > "$T/ache-div7.ache"
for n in 1 2 3 4 5 6 7; do check_diff "$T/ache-div$n.ache"; done
for n in 1 2 3 4 5; do "$SEED" check "$T/ache-div$n.ache" > /dev/null || { echo "FAIL diverging body $n rejected"; exit 1; }; done
expect_fail 1 "while-true break accepted as returning" "$SEED" check "$T/ache-div6.ache" 2>/dev/null
expect_fail 1 "if-false return accepted as returning" "$SEED" check "$T/ache-div7.ache" 2>/dev/null
# accepted diverging bodies must also emit -Werror-clean C: the
# exit builtin is noreturn, so an exit-only body is not a
# missing return in C either
for n in 1 2 3 4 5; do
    "$SEED" emit-c "$T/ache-div$n.ache" > "$T/ache-div$n.c"
    cc -O2 -Wall -Wextra -Werror -o "$T/ache-div$n" "$T/ache-div$n.c"
done
[ "$("$T/ache-div3")" = "1" ] || { echo "FAIL diverging if-true value"; exit 1; }
[ "$("$T/ache-div4")" = "2" ] || { echo "FAIL diverging if-false value"; exit 1; }
expect_fail 1 "diverging exit body" "$T/ache-div2"
# the smallest int is spellable: magnitude 2^63 directly under a
# unary minus, decimal or hex, in expressions and match patterns;
# bare, overshot, or after a binary minus it stays out of range,
# and the two spellings duplicate as match arms
printf 'fn main() { print(-9223372036854775808) print(-0x8000000000000000) }\n' > "$T/ache-minint1.ache"
printf 'fn main() { print(9223372036854775808) }\n' > "$T/ache-minint2.ache"
printf 'fn main() { print(-9223372036854775809) }\n' > "$T/ache-minint3.ache"
printf 'fn main() { print(-0x8000000000000001) }\n' > "$T/ache-minint4.ache"
printf 'fn main() { print(0 - 9223372036854775808) }\n' > "$T/ache-minint5.ache"
printf 'fn main() { let x = -9223372036854775808 print(match x { -0x8000000000000000 => 7, _ => 8 }) }\n' > "$T/ache-minint6.ache"
printf 'fn main() { let x = 0 print(match x { -9223372036854775808 => 1, -0x8000000000000000 => 2, _ => 3 }) }\n' > "$T/ache-minint7.ache"
for n in 1 2 3 4 5 6 7; do check_diff "$T/ache-minint$n.ache"; done
"$SEED" check "$T/ache-minint1.ache" > /dev/null || { echo "FAIL smallest int rejected"; exit 1; }
"$SEED" check "$T/ache-minint6.ache" > /dev/null || { echo "FAIL smallest int pattern rejected"; exit 1; }
for n in 2 3 4 5 7; do expect_fail 1 "minint$n accepted" "$SEED" check "$T/ache-minint$n.ache" 2>/dev/null; done
"$SEED" emit-c "$T/ache-minint1.ache" > "$T/ache-minint.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-minint" "$T/ache-minint.c"
[ "$("$T/ache-minint")" = "-9223372036854775808
-9223372036854775808" ] || { echo "FAIL smallest int value"; "$T/ache-minint"; exit 1; }
"$SEED" emit-c "$T/ache-minint6.ache" > "$T/ache-minint6.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-minint6" "$T/ache-minint6.c"
[ "$("$T/ache-minint6")" = "7" ] || { echo "FAIL smallest int match"; exit 1; }
printf 'fn main() { print(nope) }\n' > "$T/ache-neg1.ache"
printf 'fn f(a: int) -> int { return a }\nfn main() { print(f("s")) }\n' > "$T/ache-neg2.ache"
printf 'fn main() { let xs = [1, "a"] }\n' > "$T/ache-neg3.ache"
printf 'fn main() { continue }\n' > "$T/ache-neg4.ache"
printf 'enum E { A, B(int) }\nfn main() { let e = E.C(1) }\n' > "$T/ache-neg5.ache"
printf 'fn f() { print(1) } fn main() { let x = f() print(x) }\n' > "$T/ache-neg6.ache"
printf 'fn f() -> string { return "s" } fn g(x: int) -> int { return x } fn main() { print(g(f())) }\n' > "$T/ache-neg7.ache"
printf 'fn f(a: int, a: int) -> int { return a } fn main() { print(f(1, 2)) }\n' > "$T/ache-neg8.ache"
printf 'fn main() { print(main()) }\n' > "$T/ache-neg9.ache"
printf 'fn f() { print(1) } fn main() { print(f()) }\n' > "$T/ache-neg10.ache"
printf 'enum E { A, B } fn main() { print(E.A) }\n' > "$T/ache-neg11.ache"
printf 'fn f() { print(1) } let x = f() fn main() { print(1) }\n' > "$T/ache-neg12.ache"
printf 'let x = 1 let x = 2 fn main() { print(x) }\n' > "$T/ache-neg13.ache"
printf 'let print = 1 fn main() { print(1) }\n' > "$T/ache-neg14.ache"
printf 'fn f() -> int { return 1 } let f = 2 fn main() { print(f) }\n' > "$T/ache-neg15.ache"
printf 'let x = nope fn main() { print(x) }\n' > "$T/ache-neg16.ache"
printf 'fn main() { if 1 { print(1) } }\n' > "$T/ache-neg17.ache"
printf 'fn main() { while "s" { break } }\n' > "$T/ache-neg18.ache"
printf 'fn main() { for x in 5 { print(x) } }\n' > "$T/ache-neg19.ache"
printf 'enum S { A } enum C { R } fn f() -> S { return C.R } fn main() { print(1) }\n' > "$T/ache-neg20.ache"
printf 'enum E { A(int), B } fn main() { let e = E.A("s") }\n' > "$T/ache-neg21.ache"
printf 'enum E { A(int), B } fn main() { let e = E.B() }\n' > "$T/ache-neg22.ache"
printf 'fn f() -> int { return 1 } fn main() { let f = 2 print(f()) }\n' > "$T/ache-neg23.ache"
printf 'fn main() { print(!1) }\n' > "$T/ache-neg24.ache"
printf 'fn main() { let x = 1 print(x.y) }\n' > "$T/ache-neg25.ache"
printf 'fn main() { let mut b = true b += true }\n' > "$T/ache-neg26.ache"
printf 'fn main() { eprint([1, 2]) }\n' > "$T/ache-neg27.ache"
printf 'enum S { A } enum C { R } struct P { s: S } fn main() { let p = P(C.R) }\n' > "$T/ache-neg28.ache"
printf 'fn main() { p.x = 1 }\n' > "$T/ache-neg29.ache"
printf 'fn f(a0: int, a1: int, a2: int, a3: int, a4: int, a5: int, a6: int, a7: int, a8: int, a9: int, a10: int, a11: int, a12: int, a13: int, a14: int, a15: int, a16: int, a17: int, a18: int, a19: int) -> int { return a19 } fn main() { print(f(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19)) }\n' > "$T/ache-manyparams.ache"
{ printf 'fn main() { print(1'; i=0; while [ $i -lt 600 ]; do printf '+1'; i=$((i+1)); done; printf ') }\n'; } > "$T/ache-deep.ache"
printf 'enum E { A(int), B } fn main() { let e = E.B print(match e { E.A(v) => v }) }\n' > "$T/ache-neg30.ache"
printf 'fn main() { print(match 1 { 1 => 10, _ => "s" }) }\n' > "$T/ache-neg31.ache"
printf 'fn main() { print(match 1 { _ => 1, 1 => 2 }) }\n' > "$T/ache-neg32.ache"
printf 'struct P { x: int } struct P { y: int } fn main() { print(1) }\n' > "$T/ache-neg33.ache"
printf 'struct P { x: int, x: string } fn main() { print(1) }\n' > "$T/ache-neg34.ache"
printf 'enum E { A, A } fn main() { print(1) }\n' > "$T/ache-neg35.ache"
printf 'fn f() -> int { let x = 1 } fn main() { print(f()) }\n' > "$T/ache-neg36.ache"
printf 'fn f(a) -> int { return a } fn main() { print(f(1)) }\n' > "$T/ache-neg37.ache"
printf 'fn main() -> string { return "s" }\n' > "$T/ache-neg38.ache"
printf 'struct P { x: int } enum E { A(P) } fn main() { print(1) }\n' > "$T/ache-neg39.ache"
printf 'struct P { x: int } fn P() -> int { return 1 } fn main() { print(1) }\n' > "$T/ache-neg40.ache"
printf 'fn main() { print(match [1] { _ => 1 }) }\n' > "$T/ache-neg41.ache"
printf 'fn main() { print(match 1 { }) }\n' > "$T/ache-neg42.ache"
printf 'enum E { A, B } fn main() { let e = E.A print(match e { E.A => 1, E.A => 2, _ => 0 }) }\n' > "$T/ache-neg43.ache"
printf 'fn main() { print(match 1 { x => x, _ => 0 }) }\n' > "$T/ache-neg44.ache"
printf 'fn main() { print(match 1 { "a" => 1, _ => 0 }) }\n' > "$T/ache-neg45.ache"
printf 'fn main() { print(match 1 { 1 => 1, 1 => 2, _ => 0 }) }\n' > "$T/ache-neg46.ache"
printf 'fn f() -> int { return b }\nlet a = f()\nlet b = 42\nfn main() { print(a) }\n' > "$T/ache-neg47.ache"
printf 'fn f(b: int) -> int { return b }\nlet a = f(7)\nlet b = 42\nfn main() { print(a) }\n' > "$T/ache-neg48.ache"
printf 'fn g() -> int { return b }\nfn f() -> int { return g() }\nlet a = f()\nlet b = 42\nfn main() { print(a) }\n' > "$T/ache-neg49.ache"
# nil has no type yet: every context must reject it, seed and Ache alike
printf 'fn f(s: string) -> string { return s } fn main() { print(len(f(nil))) }\n' > "$T/ache-neg50.ache"
printf 'fn main() { let x = nil print(x) }\n' > "$T/ache-neg51.ache"
printf 'let x = nil fn main() { print(x) }\n' > "$T/ache-neg52.ache"
printf 'fn main() { print(nil) }\n' > "$T/ache-neg53.ache"
printf 'fn main() { print(len(nil)) }\n' > "$T/ache-neg54.ache"
printf 'fn main() { let mut s = "a" s += nil print(s) }\n' > "$T/ache-neg55.ache"
printf 'fn main() { let xs = ["a", nil] print(xs[0]) }\n' > "$T/ache-neg56.ache"
printf 'fn f() -> string { return nil } fn main() { print(f()) }\n' > "$T/ache-neg57.ache"
# a range is only a for iterable; a struct cannot contain itself
printf 'fn main() { let x = 1..5 print(x) }\n' > "$T/ache-neg58.ache"
printf 'fn main() { for i in (1..3)..9 { print(i) } }\n' > "$T/ache-neg59.ache"
printf 'struct A { a: A } fn main() { print(1) }\n' > "$T/ache-neg60.ache"
printf 'struct A { b: B } struct B { a: A } fn main() { print(1) }\n' > "$T/ache-neg61.ache"
# a range nested inside the iterable (array literal, call argument)
# is not the iterable itself and must not consume the permission
printf 'fn main() { for i in [1..3] { print(i) } }\n' > "$T/ache-neg62.ache"
printf 'fn f(x: int) -> int { return x } fn main() { for i in [f(1..3)] { print(i) } }\n' > "$T/ache-neg63.ache"
for f in "$T/ache-neg1.ache" "$T/ache-neg2.ache" "$T/ache-neg3.ache" \
         "$T/ache-neg4.ache" "$T/ache-neg5.ache" "$T/ache-neg6.ache" \
         "$T/ache-neg7.ache" "$T/ache-neg8.ache" "$T/ache-neg9.ache" \
         "$T/ache-neg10.ache" "$T/ache-neg11.ache" "$T/ache-neg12.ache" \
         "$T/ache-neg13.ache" "$T/ache-neg14.ache" "$T/ache-neg15.ache" \
         "$T/ache-neg16.ache" "$T/ache-neg17.ache" "$T/ache-neg18.ache" \
         "$T/ache-neg19.ache" "$T/ache-neg20.ache" "$T/ache-neg21.ache" \
         "$T/ache-neg22.ache" "$T/ache-neg23.ache" "$T/ache-neg24.ache" \
         "$T/ache-neg25.ache" "$T/ache-neg26.ache" "$T/ache-neg27.ache" \
         "$T/ache-neg28.ache" "$T/ache-neg29.ache" \
         "$T/ache-manyparams.ache" "$T/ache-deep.ache" "$T/ache-neg30.ache" \
         "$T/ache-neg31.ache" "$T/ache-neg32.ache" "$T/ache-neg33.ache" \
         "$T/ache-neg34.ache" "$T/ache-neg35.ache" "$T/ache-neg36.ache" \
         "$T/ache-neg37.ache" "$T/ache-neg38.ache" "$T/ache-neg39.ache" \
         "$T/ache-neg40.ache" "$T/ache-neg41.ache" "$T/ache-neg42.ache" \
         "$T/ache-neg43.ache" "$T/ache-neg44.ache" "$T/ache-neg45.ache" \
         "$T/ache-neg46.ache" "$T/ache-neg47.ache" "$T/ache-neg48.ache" "$T/ache-neg49.ache" \
         "$T/ache-neg50.ache" "$T/ache-neg51.ache" "$T/ache-neg52.ache" \
         "$T/ache-neg53.ache" "$T/ache-neg54.ache" "$T/ache-neg55.ache" \
         "$T/ache-neg56.ache" "$T/ache-neg57.ache" "$T/ache-neg58.ache" "$T/ache-neg59.ache" \
         "$T/ache-neg60.ache" "$T/ache-neg61.ache" "$T/ache-neg62.ache" \
         "$T/ache-neg63.ache"; do check_diff "$f"; done
# review regressions: programs the checker must reject
reject() {
    printf '%s\n' "$2" > "$T/ache-reject.ache"
    # Exactly rc 1: a crash (139) or hang (124) is not a rejection.
    rc=0; $TO "$SEED" check "$T/ache-reject.ache" 2>/dev/null || rc=$?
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
printf 'fn main() { let f = |x| x + 1 print(f(1)) }\n' > "$T/ache-lambda.ache"
check_diff "$T/ache-lambda.ache"
# a bad call target still checks its arguments first
printf 'fn main() { print((1)(nope)) }\n' > "$T/ache-badcallee.ache"
check_diff "$T/ache-badcallee.ache"
# a bare payload variant pattern would silently drop the payload;
# (_) is the explicit spelling, in seed and self-hosted checker alike
printf 'enum E { A(int), B } fn main() { let e = E.A(7) print(match e { E.A => 1, E.B => 2 }) }\n' > "$T/ache-barepat.ache"
check_diff "$T/ache-barepat.ache"
reject "bare payload pattern" 'enum E { A(int), B } fn main() { let e = E.A(7) print(match e { E.A => 1, E.B => 2 }) }'
# the diagnostic points at the offending arm, not the match, and
# names the (_) spelling
printf 'enum E { A(int), B }\nfn main() {\n    let e = E.A(7)\n    print(match e {\n        E.A => 1,\n        E.B => 2\n    })\n}\n' > "$T/ache-barepat2.ache"
err=$("$SEED" check "$T/ache-barepat2.ache" 2>&1 >/dev/null) || true
case "$err" in
    "error 5:"*"(_) to ignore it: 'A'") ;;
    *) echo "FAIL bare payload diagnostic: $err"; exit 1 ;;
esac
check_diff "$T/ache-barepat2.ache"
printf 'enum E { A(int), B } fn main() { let e = E.A(7) print(match e { E.A(_) => 1, E.B => 2 }) }\n' > "$T/ache-wildpat.ache"
check_diff "$T/ache-wildpat.ache"
# bool match with both arms is exhaustive without a wildcard
printf 'fn main() { print(match true { true => "yes", false => "no" }) print(match false { false => "no", true => "yes" }) }\n' > "$T/ache-boolmatch.ache"
check_diff "$T/ache-boolmatch.ache"
"$SEED" emit-c "$T/ache-boolmatch.ache" > "$T/ache-boolmatch.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-boolmatch" "$T/ache-boolmatch.c"
[ "$("$T/ache-boolmatch")" = "yes
no" ] || { echo "FAIL bool match exhaustive"; exit 1; }
# a bare expression statement discards its value explicitly, so it
# compiles under -Werror; it is still evaluated (assignment lands,
# and a trapping expression still traps)
printf 'struct P { x: int }\nfn main() { [1, 2] let mut x = 1 1 x P(1) "s" 1.5 true match 1 { 1 => 10, _ => 20 } x = 2 print(x) }\n' > "$T/ache-exprstmt.ache"
"$SEED" emit-c "$T/ache-exprstmt.ache" > "$T/ache-exprstmt.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-exprstmt" "$T/ache-exprstmt.c"
[ "$("$T/ache-exprstmt")" = "2" ] || { echo "FAIL expression statement"; exit 1; }
check_diff "$T/ache-exprstmt.ache"
printf 'fn main() { 1 / 0 print(1) }\n' > "$T/ache-exprtrap.ache"
"$SEED" emit-c "$T/ache-exprtrap.ache" > "$T/ache-exprtrap.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-exprtrap" "$T/ache-exprtrap.c"
expect_fail 1 "expression statement trap ran" "$T/ache-exprtrap" > "$T/ache-exprtrap.out" 2> "$T/ache-exprtrap.err"
grep -q "division by zero" "$T/ache-exprtrap.err" || { echo "FAIL expression statement trap message"; exit 1; }
# shadowing initializer reads the outer binding
printf 'fn main() { let x = 10 if true { let x = x + 1 print(x) } }\n' > "$T/ache-shadow.ache"
"$SEED" emit-c "$T/ache-shadow.ache" > "$T/ache-shadow.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-shadow" "$T/ache-shadow.c"
[ "$("$T/ache-shadow")" = "11" ] || { echo "FAIL shadow initializer"; exit 1; }
# a shadowing declaration must not collide with a literal x_1 name
printf 'enum E { A(int), B }\nlet mut x = 100\nlet mut x_1 = 200\nfn main() { print(match E.A(7) { E.A(x) => x + x_1, E.B => 0 }) }\n' > "$T/ache-shadowcoll1.ache"
"$SEED" emit-c "$T/ache-shadowcoll1.ache" > "$T/ache-shadowcoll1.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-shadowcoll1" "$T/ache-shadowcoll1.c"
[ "$("$T/ache-shadowcoll1")" = "207" ] || { echo "FAIL shadow collision match binder"; exit 1; }
printf 'fn main() { let x_1 = 10 let x = 1 if true { let x = 2 print(x + x_1) } }\n' > "$T/ache-shadowcoll2.ache"
"$SEED" emit-c "$T/ache-shadowcoll2.ache" > "$T/ache-shadowcoll2.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-shadowcoll2" "$T/ache-shadowcoll2.c"
[ "$("$T/ache-shadowcoll2")" = "12" ] || { echo "FAIL shadow collision local"; exit 1; }
printf 'fn main() { let x = 1 if true { let x = 2 let x_1 = 10 print(x + x_1) } }\n' > "$T/ache-shadowcoll3.ache"
"$SEED" emit-c "$T/ache-shadowcoll3.ache" > "$T/ache-shadowcoll3.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-shadowcoll3" "$T/ache-shadowcoll3.c"
[ "$("$T/ache-shadowcoll3")" = "12" ] || { echo "FAIL shadow collision reverse order"; exit 1; }
# emit-c failure leaves stdout empty
printf 'struct Node { next: Node }\nfn main() { print(1) }\n' > "$T/ache-cyclic.ache"
expect_fail 1 "cyclic struct accepted" "$SEED" emit-c "$T/ache-cyclic.ache" > "$T/ache-cyclic.out" 2>/dev/null
[ ! -s "$T/ache-cyclic.out" ] || { echo "FAIL emit-c wrote partial output"; exit 1; }
# runtime traps: missing map key and out-of-range chr compile clean and trap
printf 'fn main() { let mut m = map_new() print(map_get(m, "nope")) }\n' > "$T/ache-mapmiss.ache"
"$SEED" emit-c "$T/ache-mapmiss.ache" > "$T/ache-mapmiss.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-mapmiss" "$T/ache-mapmiss.c"
expect_fail 1 "map_get missing key" "$T/ache-mapmiss" 2>/dev/null
# chr(0) traps too: strings cannot hold NUL, so it must not silently
# become the empty string (same rule as read_file/read_line above).
for bad_chr in 0 256 -1; do
    printf 'fn main() { print(len(chr(%s))) }\n' "$bad_chr" > "$T/ache-chr.ache"
    "$SEED" emit-c "$T/ache-chr.ache" > "$T/ache-chr.c"
    cc -O2 -Wall -Wextra -Werror -o "$T/ache-chr" "$T/ache-chr.c"
    rc=0; err=$("$T/ache-chr" 2>&1 >/dev/null) || rc=$?
    [ $rc -eq 1 ] && [ "$err" = "chr out of range" ] || { echo "FAIL chr($bad_chr) rc=$rc err=$err"; exit 1; }
done
printf 'fn main() { print(len(chr(1))) print(len(chr(255))) }\n' > "$T/ache-chr.ache"
"$SEED" emit-c "$T/ache-chr.ache" > "$T/ache-chr.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-chr" "$T/ache-chr.c"
[ "$("$T/ache-chr")" = "1
1" ] || { echo "FAIL chr bounds"; exit 1; }
# deep non-tail recursion traps with a diagnostic instead of SIGSEGV;
# moderate recursion still runs (the guard is not a depth limit)
printf 'fn f(n: int) -> int { if n == 0 { return 0 } return f(n - 1) + len(str(n)) }\nfn main() { print(f(500000)) }\n' > "$T/ache-deep.ache"
"$SEED" emit-c "$T/ache-deep.ache" > "$T/ache-deep.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-deep" "$T/ache-deep.c"
rc=0; err=$($TO "$T/ache-deep" 2>&1 >/dev/null) || rc=$?
[ $rc -eq 1 ] && [ "$err" = "stack overflow" ] || { echo "FAIL deep recursion rc=$rc err=$err"; exit 1; }
printf 'fn f(n: int) -> int { if n == 0 { return 0 } return f(n - 1) + 1 }\nfn main() { print(f(10000)) }\n' > "$T/ache-deep.ache"
"$SEED" emit-c "$T/ache-deep.ache" > "$T/ache-deep.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-deep" "$T/ache-deep.c"
[ "$("$T/ache-deep")" = "10000" ] || { echo "FAIL moderate recursion"; exit 1; }
# out of memory is its own diagnostic: every prelude allocation is
# checked, so a failed malloc/realloc/calloc exits 1 with "out of
# memory" instead of segfaulting into the stack-overflow handler.
# ulimit -v is only enforced on Linux; elsewhere skip the run (the
# routing greps still pin all three wrappers into the prelude).
printf 'fn main() { let mut s = "x" let mut i = 0 while i < 40 { s = s + s i = i + 1 } print(len(s)) }\n' > "$T/ache-oom.ache"
"$SEED" emit-c "$T/ache-oom.ache" > "$T/ache-oom.c"
grep -qx '#define malloc ache_xmalloc' "$T/ache-oom.c" || { echo "FAIL malloc not routed to checked wrapper"; exit 1; }
grep -qx '#define calloc ache_xcalloc' "$T/ache-oom.c" || { echo "FAIL calloc not routed to checked wrapper"; exit 1; }
grep -qx '#define realloc ache_xrealloc' "$T/ache-oom.c" || { echo "FAIL realloc not routed to checked wrapper"; exit 1; }
cc -O2 -Wall -Wextra -Werror -o "$T/ache-oom" "$T/ache-oom.c"
if [ "$(uname -s)" = "Linux" ]; then
    rc=0; err=$( (ulimit -v 65536; exec $TO "$T/ache-oom") 2>&1 >/dev/null ) || rc=$?
    [ $rc -eq 1 ] && [ "$err" = "out of memory" ] || { echo "FAIL oom rc=$rc err=$err"; exit 1; }
    # the seed compiler itself is under the same rule: checking a
    # huge file under a tight address-space limit exits 1 with a
    # diagnostic, never a bare segfault
    awk 'BEGIN{print "fn main() {"; for(i=0;i<500000;i++) print "print(1)"; print "}"}' > "$T/ache-big.ache"
    rc=0; err=$( (ulimit -v 32768; exec $TO "$SEED" check "$T/ache-big.ache") 2>&1 >/dev/null ) || rc=$?
    [ $rc -eq 1 ] && [ "$err" = "error: out of memory" ] || { echo "FAIL seed oom rc=$rc err=$err"; exit 1; }
fi
# read_file loops instead of fseek/ftell: pipes and /proc work,
# a directory is an error, not an empty string
printf 'fn main() { print(read_file("/dev/stdin")) }\n' > "$T/ache-rfpipe.ache"
"$SEED" emit-c "$T/ache-rfpipe.ache" > "$T/ache-rfpipe.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-rfpipe" "$T/ache-rfpipe.c"
[ "$(printf hello | "$T/ache-rfpipe")" = "hello" ] || { echo "FAIL read_file pipe"; exit 1; }
[ "$(head -c 200000 /dev/zero | tr '\0' x | "$T/ache-rfpipe" | wc -c)" = "200001" ] || { echo "FAIL read_file big pipe"; exit 1; }
printf 'fn main() { print(len(read_file("/proc/version")) > 0) }\n' > "$T/ache-rfproc.ache"
"$SEED" emit-c "$T/ache-rfproc.ache" > "$T/ache-rfproc.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-rfproc" "$T/ache-rfproc.c"
[ "$("$T/ache-rfproc")" = "1" ] || { echo "FAIL read_file /proc"; exit 1; }
printf 'fn main() { print(len(read_file("/tmp"))) }\n' > "$T/ache-rfdir.ache"
"$SEED" emit-c "$T/ache-rfdir.ache" > "$T/ache-rfdir.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-rfdir" "$T/ache-rfdir.c"
expect_fail 2 "read_file directory" "$T/ache-rfdir" 2>/dev/null
# IO failures exit 2 everywhere: a generated program trapping in
# read_file/list_dir/read_line/read_stdin, the seed CLI, and the
# self-hosted tools (which read their input through read_file)
# must agree, or scripts cannot tell a missing file from a
# source error. NUL input stays 1: that is bad content, not IO.
printf 'fn main() { print(read_file("'"$T"'/ache-no-such-file-xyz")) }\n' > "$T/ache-rfmiss.ache"
"$SEED" emit-c "$T/ache-rfmiss.ache" > "$T/ache-rfmiss.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-rfmiss" "$T/ache-rfmiss.c"
expect_fail 2 "read_file missing" "$T/ache-rfmiss" 2>/dev/null
expect_fail 2 "seed lex missing" "$SEED" lex "$T/ache-no-such-file-xyz" 2>/dev/null
expect_fail 2 "self-hosted lex missing" "$T/ache-lex" "$T/ache-no-such-file-xyz" 2>/dev/null
printf 'fn main() { print(1) }\n' | "$SEED" check /dev/stdin > /dev/null || { echo "FAIL seed check pipe"; exit 1; }
expect_fail 2 "seed check directory" "$SEED" check /tmp 2>/dev/null
# leading-zero literals are decimal, unused params compile, print is void
printf 'fn f(a: int) -> int { return 010 } fn main() { print(f(2)) }\n' > "$T/ache-octal.ache"
"$SEED" emit-c "$T/ache-octal.ache" > "$T/ache-octal.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-octal" "$T/ache-octal.c"
[ "$("$T/ache-octal")" = "10" ] || { echo "FAIL leading zero literal"; exit 1; }
printf 'fn main() { let x = print(1) print(x) }\n' > "$T/ache-printvoid.ache"
expect_fail 1 "print bound as value" "$SEED" check "$T/ache-printvoid.ache" 2>/dev/null
# returning a void call is a statement; bare/void return in main exits 0
printf 'fn f() { return print(1) } fn main() { f() return print(2) }\n' > "$T/ache-retvoid.ache"
"$SEED" emit-c "$T/ache-retvoid.ache" > "$T/ache-retvoid.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-retvoid" "$T/ache-retvoid.c"
[ "$("$T/ache-retvoid")" = "1
2" ] || { echo "FAIL return void call"; exit 1; }
printf 'fn main() { print(1) return }\n' > "$T/ache-retbare.ache"
"$SEED" emit-c "$T/ache-retbare.ache" > "$T/ache-retbare.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-retbare" "$T/ache-retbare.c"
"$T/ache-retbare" > /dev/null || { echo "FAIL bare return in main"; exit 1; }
# field type comes from the owner struct, not the first same-named field;
# a local may shadow an enum name
printf 'struct Other { v: int } struct Inner { v: string } struct Outer { inner: Inner } fn f() -> Inner { return Inner("s") } fn main() { let o = Outer(Inner("t")) print(o.inner.v) print(f().v) }\n' > "$T/ache-fieldowner.ache"
"$SEED" emit-c "$T/ache-fieldowner.ache" > "$T/ache-fieldowner.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-fieldowner" "$T/ache-fieldowner.c"
[ "$("$T/ache-fieldowner")" = "t
s" ] || { echo "FAIL field owner type"; exit 1; }
printf 'struct Q { x: int } struct P { x: string } fn f() -> P { return P("s") } fn g(v: int) -> int { return v } fn main() { print(g(f().x)) }\n' > "$T/ache-fieldowner-neg.ache"
check_diff "$T/ache-fieldowner-neg.ache"
printf 'struct P { x: int } enum E { A, B } fn main() { let E = P(7) print(E.x) }\n' > "$T/ache-enumshadow.ache"
"$SEED" emit-c "$T/ache-enumshadow.ache" > "$T/ache-enumshadow.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-enumshadow" "$T/ache-enumshadow.c"
[ "$("$T/ache-enumshadow")" = "7" ] || { echo "FAIL enum name shadowed by local"; exit 1; }
# a variable may share its type's name; generated C must still compile
printf 'enum E { A, B } fn f(E: E) -> int { return match E { E.A => 1, E.B => 2 } } fn main() { let E = E.B print(f(E)) print(match E { E.A => 10, E.B => 20 }) }\n' > "$T/ache-typename.ache"
"$SEED" emit-c "$T/ache-typename.ache" > "$T/ache-typename.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-typename" "$T/ache-typename.c"
[ "$("$T/ache-typename")" = "2
20" ] || { echo "FAIL variable named as its type"; exit 1; }
printf 'enum E { A, B } fn main() { for E in 0..match E.B { E.A => 1, E.B => 2 } { print(E) } }\n' > "$T/ache-forshadow.ache"
"$SEED" emit-c "$T/ache-forshadow.ache" > "$T/ache-forshadow.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-forshadow" "$T/ache-forshadow.c"
[ "$("$T/ache-forshadow")" = "0
1" ] || { echo "FAIL loop variable shadows enum in bound"; exit 1; }
# emitter written in Ache: output must match the seed emit-c byte for
# byte (stdout, stderr and exit code) on every fixture below
"$SEED" emit-c compiler/emit.ache > "$T/ache-emit.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-emit" "$T/ache-emit.c"
emit_diff() {
    se=0; $TO "$SEED" emit-c "$1" > "$T/ache-seed.c" 2> "$T/ache-seed.err" || se=$?
    ee=0; $TO "$T/ache-emit" "$1" > "$T/ache-self.c" 2> "$T/ache-self.err" || ee=$?
    if [ $se -ne $ee ]; then echo "FAIL emit exit differs: $1"; exit 1; fi
    # Equal is not enough: both sides crashing, hanging or missing
    # identically must not pass. Fixtures exist, so 2 (usage/IO) is
    # a harness error here too; only 0 (accept) and 1 (reject) pass.
    [ $se -le 1 ] || { echo "FAIL emit exit not clean: $1 (rc=$se)"; exit 1; }
    diff "$T/ache-seed.c" "$T/ache-self.c"
    diff "$T/ache-seed.err" "$T/ache-self.err"
}
printf 'fn add(a: int, b: int) -> int { return a + b }\nfn greet(name: string) -> string { return "hi " + name }\nfn ratio(x: float) -> float { return x / 2.0 }\nfn neg(b: bool) -> bool { return !b }\nfn main() { print(add(1_000, 010)) print(greet("ache")) print(ratio(3.0)) print(neg(true)) print("a" == "a") print("a" != "b") print(7 %% 3) print(1 << 4) print(256 >> 2) print(-5) print(len("hello")) eprint(true) eprint(1.5) print(str(42) + chr(33)) }\n' > "$T/ache-emit1.ache"
emit_diff "$T/ache-emit1.ache"
printf 'fn f() { return print(1) } fn main() { f() return print(2) }\n' > "$T/ache-emit2.ache"
emit_diff "$T/ache-emit2.ache"
for f in examples/*.ache examples/vision/hello.ache compiler/*.ache; do emit_diff "$f"; done
emit_diff "$T/ache-cyclic.ache"
emit_diff "$T/ache-neg50.ache"
emit_diff "$T/ache-shadowcoll1.ache"
emit_diff "$T/ache-shadowcoll2.ache"
emit_diff "$T/ache-shadowcoll3.ache"
printf 'fn main() { let mut xs = [1] match 1 { 1 => push(xs, 42), _ => push(xs, 0) } print(xs[0]) }\n' > "$T/ache-voidarm.ache"
check_diff "$T/ache-voidarm.ache"
emit_diff "$T/ache-voidarm.ache"
emit_diff "$T/ache-boolmatch.ache"
emit_diff "$T/ache-badcallee.ache"
emit_diff "$T/ache-lambda.ache"
emit_diff "$T/ache-exprstmt.ache"
emit_diff "$T/ache-exprtrap.ache"
check_diff "$T/ache-badesc.ache"
emit_diff "$T/ache-badesc.ache"
emit_diff "$T/ache-escapes.ache"
# stage 2: the Ache-written emitter, compiled from its own output,
# emits byte-identical C for itself again
"$T/ache-emit" compiler/emit.ache > "$T/ache-stage2.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-emit2" "$T/ache-stage2.c"
"$T/ache-emit2" compiler/emit.ache > "$T/ache-stage3.c"
diff "$T/ache-stage2.c" "$T/ache-stage3.c"
# a long call chain from a global initializer is not deep nesting
{ i=0; while [ $i -lt 199 ]; do echo "fn f$i() -> int { return f$((i+1))() }"; i=$((i+1)); done
  echo 'fn f199() -> int { return 42 }'; echo 'let a = f0()'; echo 'fn main() { print(a) }'; } > "$T/ache-chain.ache"
check_diff "$T/ache-chain.ache"
emit_diff "$T/ache-chain.ache"
# the initializer walk stacks scopes per call frame: a callee's locals
# must not overwrite the caller's, or a parameter shadowing a later
# global is forgotten (false error) and a callee local named like a
# later global hides a real use-before-initialization (missed error)
printf 'fn f() -> int { let q = 2 return q }\nfn g(later: int) -> int { let t = f() return later + t }\nlet a = g(5)\nlet later = 10\nfn main() { print(a) }\n' > "$T/ache-initframe1.ache"
"$SEED" check "$T/ache-initframe1.ache" > /dev/null || { echo "FAIL init frame shadow"; exit 1; }
check_diff "$T/ache-initframe1.ache"
emit_diff "$T/ache-initframe1.ache"
printf 'fn f() -> int { let later = 2 return later }\nfn g(p: int) -> int { let t = f() return later + t + p }\nlet a = g(1)\nlet later = 10\nfn main() { print(a) }\n' > "$T/ache-initframe2.ache"
expect_fail 1 "init frame hides uninitialized global" "$SEED" check "$T/ache-initframe2.ache" 2>/dev/null
check_diff "$T/ache-initframe2.ache"
emit_diff "$T/ache-initframe2.ache"
# a lambda reachable from a global initializer is rejected as
# unsupported, not misreported by the initializer walk: its
# parameter shadowing a later global is a binder, not a use
# before initialization
printf 'fn g() -> int { let f = |later| later + 1 return f(5) }\nlet a = g()\nlet later = 10\nfn main() { print(a) }\n' > "$T/ache-initlambda.ache"
rc=0; "$SEED" check "$T/ache-initlambda.ache" 2> "$T/ache-initlambda.err" || rc=$?
[ $rc -eq 1 ] && grep -q "lambda not supported yet" "$T/ache-initlambda.err" || { echo "FAIL init lambda diagnostic rc=$rc"; cat "$T/ache-initlambda.err"; exit 1; }
check_diff "$T/ache-initlambda.ache"
emit_diff "$T/ache-initlambda.ache"
# pack must not write a module the reader calls corrupt: a left-deep
# chain in the window past the reader's AST depth limit (but under
# the checker's) is refused, and an existing output is left alone
{ printf 'fn main() { print(1'; i=1; while [ $i -lt 510 ]; do printf '+1'; i=$((i+1)); done; printf ') }\n'; } > "$T/ache-packdeep.ache"
printf 'sentinel\n' > "$T/ache-packdeep.acheb"
expect_fail 1 "pack wrote a too-deep module" "$SEED" pack "$T/ache-packdeep.ache" "$T/ache-packdeep.acheb" 2>/dev/null
[ "$(cat "$T/ache-packdeep.acheb")" = "sentinel" ] || { echo "FAIL pack clobbered output on refusal"; exit 1; }
# typedefs emit in dependency order, in the repeated-scan order: a
# type whose dependency is declared after it waits a round, so B and
# C (independent) precede A even though A is declared first. A long
# reverse dependency chain must stay near-linear, not cubic.
printf 'struct A { x: C }\nstruct B { x: int }\nstruct C { x: int }\nfn main() { print(1) }\n' > "$T/ache-typedef-order.ache"
emit_diff "$T/ache-typedef-order.ache"
{ i=0; while [ $i -lt 399 ]; do echo "struct S$i { x: S$((i+1)) }"; i=$((i+1)); done
  echo 'struct S399 { x: int }'; echo 'fn main() { print(1) }'; } > "$T/ache-revtypes.ache"
emit_diff "$T/ache-revtypes.ache"
printf 'struct A { x: B }\nstruct B { x: A }\nfn main() { print(1) }\n' > "$T/ache-cyclic2.ache"
emit_diff "$T/ache-cyclic2.ache"
# range bounds evaluate left to right: the lower bound is read before
# the upper bound's side effects run
printf 'let mut x = 0\nfn hi() -> int { x = 5 return 3 }\nfn main() { for i in x..hi() { print(i) } print(x) }\n' > "$T/ache-rangeorder.ache"
"$SEED" emit-c "$T/ache-rangeorder.ache" > "$T/ache-rangeorder.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-rangeorder" "$T/ache-rangeorder.c"
[ "$("$T/ache-rangeorder")" = "0
1
2
5" ] || { echo "FAIL range bound order"; exit 1; }
emit_diff "$T/ache-rangeorder.ache"
# push/map_set mutate through their first argument: a temporary target
# would silently discard the mutation, so it is an error
printf 'fn main() { push([1, 2], 3) }\n' > "$T/ache-pushtemp.ache"
expect_fail 1 "push to temporary accepted" "$SEED" check "$T/ache-pushtemp.ache" 2>/dev/null
check_diff "$T/ache-pushtemp.ache"
emit_diff "$T/ache-pushtemp.ache"
printf 'fn main() { push(split("a,b", ","), "c") }\n' > "$T/ache-pushsplit.ache"
expect_fail 1 "push to call result accepted" "$SEED" check "$T/ache-pushsplit.ache" 2>/dev/null
check_diff "$T/ache-pushsplit.ache"
emit_diff "$T/ache-pushsplit.ache"
printf 'fn main() { map_set(map_new(), "k", 1) }\n' > "$T/ache-mapsettemp.ache"
expect_fail 1 "map_set on temporary accepted" "$SEED" check "$T/ache-mapsettemp.ache" 2>/dev/null
check_diff "$T/ache-mapsettemp.ache"
emit_diff "$T/ache-mapsettemp.ache"
# ? and ?. parse (so the tokens keep their meaning reserved) but
# Option/Result are not in yet: check rejects them with a directed
# message instead of passing and dying in codegen
printf 'fn f() -> int { return 1 }\nfn main() { print(f()?) }\n' > "$T/ache-tryop.ache"
expect_fail 1 "? accepted by check" "$SEED" check "$T/ache-tryop.ache" 2>/dev/null
check_diff "$T/ache-tryop.ache"
emit_diff "$T/ache-tryop.ache"
printf 'struct P { x: int }\nfn main() { let p = P(1) print(p?.x) }\n' > "$T/ache-optchain.ache"
"$SEED" parse "$T/ache-optchain.ache" > "$T/ache-seed.ast"
"$T/ache-parse" "$T/ache-optchain.ache" > "$T/ache-self.ast"
diff "$T/ache-seed.ast" "$T/ache-self.ast"
grep -qF '(try ?.' "$T/ache-seed.ast" || { echo "FAIL ?. not kept on try node"; exit 1; }
expect_fail 1 "?. accepted by check" "$SEED" check "$T/ache-optchain.ache" 2>/dev/null
check_diff "$T/ache-optchain.ache"
emit_diff "$T/ache-optchain.ache"
# compound assignment evaluates its target exactly once, before the
# right side: the index function runs once and the element it named
# is the element updated
printf 'let mut n = 0\nfn idx() -> int { n = n + 1 return n }\nfn main() { let mut xs = [10, 20, 30] xs[idx()] += 100 print(xs[0]) print(xs[1]) print(xs[2]) print(n) }\n' > "$T/ache-cmpidx.ache"
"$SEED" emit-c "$T/ache-cmpidx.ache" > "$T/ache-cmpidx.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-cmpidx" "$T/ache-cmpidx.c"
[ "$("$T/ache-cmpidx")" = "10
120
30
1" ] || { echo "FAIL compound index assignment"; exit 1; }
emit_diff "$T/ache-cmpidx.ache"
# the target is read before the right side runs, for fields too
printf 'struct G { s: int, f: float, t: string }\nlet mut g = G(10, 1.5, "a")\nfn bump() -> int { g.s = 99 return 1 }\nfn main() { g.s += bump() print(g.s) g.f += 2.5 print(g.f) g.t += "b" print(g.t) let mut ss = ["x", "y"] ss[1] += "z" print(ss[1]) }\n' > "$T/ache-cmpfield.ache"
"$SEED" emit-c "$T/ache-cmpfield.ache" > "$T/ache-cmpfield.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-cmpfield" "$T/ache-cmpfield.c"
[ "$("$T/ache-cmpfield")" = "11
4
ab
yz" ] || { echo "FAIL compound field assignment"; exit 1; }
emit_diff "$T/ache-cmpfield.ache"
# an indexed compound target is also read before the right side runs,
# even when the right side rewrites that same element
printf 'let mut xs = [10, 20]\nlet mut ss = ["a", "b"]\nfn bump() -> int { xs[0] = 99 return 1 }\nfn bumps() -> string { ss[0] = "z" return "b" }\nfn main() { xs[0] += bump() print(xs[0]) ss[0] += bumps() print(ss[0]) }\n' > "$T/ache-cmpread.ache"
"$SEED" emit-c "$T/ache-cmpread.ache" > "$T/ache-cmpread.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-cmpread" "$T/ache-cmpread.c"
[ "$("$T/ache-cmpread")" = "11
ab" ] || { echo "FAIL compound index read order"; exit 1; }
emit_diff "$T/ache-cmpread.ache"
# %= completes the arithmetic compound assignments: int-only like
# binary %, same ache_mod trap, target read before the right side
printf 'struct G { s: int }\nlet mut g = G(29)\nlet mut n = 0\nfn idx() -> int { n = n + 1 return n }\nfn main() { let mut x = 17 x %%= 5 print(x) print(x %%= 1) let mut y = 0 - 17 y %%= 5 print(y) g.s %%= 7 print(g.s) let mut xs = [10, 23, 30] xs[idx()] %%= 6 print(xs[0]) print(xs[1]) print(xs[2]) print(n) let mut m = 0 - 9223372036854775807 - 1 m %%= 0 - 1 print(m) }\n' > "$T/ache-cmpmod.ache"
"$SEED" emit-c "$T/ache-cmpmod.ache" > "$T/ache-cmpmod.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-cmpmod" "$T/ache-cmpmod.c"
[ "$("$T/ache-cmpmod")" = "2
0
-2
1
10
5
30
1
0" ] || { echo "FAIL compound modulo assignment"; exit 1; }
check_diff "$T/ache-cmpmod.ache"
emit_diff "$T/ache-cmpmod.ache"
printf 'fn main() { let mut x = 5 x %%= 0 print(x) }\n' > "$T/ache-cmpmod0.ache"
"$SEED" emit-c "$T/ache-cmpmod0.ache" > "$T/ache-cmpmod0.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-cmpmod0" "$T/ache-cmpmod0.c"
rc=0; "$T/ache-cmpmod0" > "$T/ache-cmpmod0.out" 2> "$T/ache-cmpmod0.err" || rc=$?
[ $rc -eq 1 ] && [ ! -s "$T/ache-cmpmod0.out" ] && grep -q "division by zero" "$T/ache-cmpmod0.err" || { echo "FAIL compound modulo zero trap rc=$rc"; exit 1; }
printf 'fn main() { let mut f = 5.5 f %%= 2.0 print(f) }\n' > "$T/ache-cmpmodfloat.ache"
rc=0; "$SEED" check "$T/ache-cmpmodfloat.ache" 2> "$T/ache-cmpmodfloat.err" || rc=$?
[ $rc -eq 1 ] && grep -qF "operator needs int operands: '%='" "$T/ache-cmpmodfloat.err" || { echo "FAIL float compound modulo rc=$rc"; exit 1; }
check_diff "$T/ache-cmpmodfloat.ache"
emit_diff "$T/ache-cmpmodfloat.ache"
printf 'fn main() { let mut s = "a" s %%= "b" }\n' > "$T/ache-cmpmodstr.ache"
check_diff "$T/ache-cmpmodstr.ache"
emit_diff "$T/ache-cmpmodstr.ache"
# an assignment expression has the type of its target, not always int
printf 'enum E { A(string), B }\nfn main() { let mut s = "a" print(s = "b") print(s += "c") let mut f = 1.5 print(f = 2.5) let mut b = true print(b = false) let mut xs = [1, 2] print(xs[1] += 10) let e = E.A(s = "z") print(match e { E.A(v) => v, E.B => "x" }) }\n' > "$T/ache-assigntype.ache"
"$SEED" emit-c "$T/ache-assigntype.ache" > "$T/ache-assigntype.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-assigntype" "$T/ache-assigntype.c"
[ "$("$T/ache-assigntype")" = "b
bc
2.5
0
12
z" ] || { echo "FAIL assignment expression type"; exit 1; }
check_diff "$T/ache-assigntype.ache"
emit_diff "$T/ache-assigntype.ache"
# plain indexed assignment is an expression too: it yields the stored
# value (int and string), it is not a void statement
printf 'fn main() { let mut xs = [1, 2] print(xs[0] = 9) print((xs[1] = 8) + 1) let mut ss = ["a"] print(ss[0] = "z") print((ss[0] = "y") + "!") print(xs[0]) print(ss[0]) }\n' > "$T/ache-assignidx.ache"
"$SEED" emit-c "$T/ache-assignidx.ache" > "$T/ache-assignidx.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-assignidx" "$T/ache-assignidx.c"
[ "$("$T/ache-assignidx")" = "9
9
z
y!
9
y" ] || { echo "FAIL indexed assignment expression value"; exit 1; }
check_diff "$T/ache-assignidx.ache"
emit_diff "$T/ache-assignidx.ache"
printf 'enum E { A, B } fn main() { let mut e = E.A print(e = E.B) }\n' > "$T/ache-assignenum.ache"
expect_fail 1 "print enum assignment accepted" "$SEED" check "$T/ache-assignenum.ache" 2>/dev/null
check_diff "$T/ache-assignenum.ache"
# negative literal patterns work, and duplicate arms are caught by
# value, not spelling: 01 is 1, 1_0 is 10, -0 is 0, 1.50 is 1.5
printf 'fn main() { let x = 0 - 2 print(match x { -2 => "neg2", -1 => "neg1", 0 => "zero", _ => "other" }) let f = 0.0 - 1.5 print(match f { -1.5 => "negf", 1.5 => "posf", _ => "other" }) print(match 3 { 01 => "a", 2 => "b", _ => "c" }) }\n' > "$T/ache-negpat.ache"
"$SEED" emit-c "$T/ache-negpat.ache" > "$T/ache-negpat.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-negpat" "$T/ache-negpat.c"
[ "$("$T/ache-negpat")" = "neg2
negf
c" ] || { echo "FAIL negative match pattern"; exit 1; }
"$SEED" parse "$T/ache-negpat.ache" > "$T/ache-seed.ast"
"$T/ache-parse" "$T/ache-negpat.ache" > "$T/ache-self.ast"
diff "$T/ache-seed.ast" "$T/ache-self.ast"
check_diff "$T/ache-negpat.ache"
emit_diff "$T/ache-negpat.ache"
for dup in 'match 1 { 01 => "a", 1 => "b", _ => "c" }' \
           'match 10 { 1_0 => "a", 10 => "b", _ => "c" }' \
           'match 0 { -0 => "a", 0 => "b", _ => "c" }' \
           'match 1.5 { 1.50 => "a", 1.5 => "b", _ => "c" }' \
           'match 0 - 1 { -1 => "a", -01 => "b", _ => "c" }'; do
    printf 'fn main() { print(%s) }\n' "$dup" > "$T/ache-duppat.ache"
    expect_fail 1 "duplicate pattern accepted: $dup" "$SEED" check "$T/ache-duppat.ache" 2>/dev/null
    check_diff "$T/ache-duppat.ache"
    emit_diff "$T/ache-duppat.ache"
done
# duplicate-arm checking is a hash set, not a scan of previous arms:
# 8000 arms check in milliseconds, and a duplicate at the very end
# is still caught, seed and Ache alike
awk 'BEGIN { printf "fn main() { print(match 1 { "; for (i = 0; i < 8000; i++) printf "%d => %d, ", i, i; printf "_ => 0 }) }\n" }' > "$T/ache-bigmatch.ache"
check_diff "$T/ache-bigmatch.ache"
awk 'BEGIN { printf "fn main() { print(match 1 { "; for (i = 0; i < 8000; i++) printf "%d => %d, ", i, i; printf "42 => 0, _ => 0 }) }\n" }' > "$T/ache-bigmatchdup.ache"
check_diff "$T/ache-bigmatchdup.ache"
emit_diff "$T/ache-bigmatchdup.ache"
# trim builtin: strips space, tab, newline and carriage return
printf 'fn main() { print("[" + trim("  hi there \\t\\n") + "]") print("[" + trim("\\r\\n\\t ") + "]") print("[" + trim("x") + "]") print(len(trim("  a b  "))) }\n' > "$T/ache-trim.ache"
"$SEED" emit-c "$T/ache-trim.ache" > "$T/ache-trim.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-trim" "$T/ache-trim.c"
[ "$("$T/ache-trim")" = "[hi there]
[]
[x]
3" ] || { echo "FAIL trim builtin"; exit 1; }
check_diff "$T/ache-trim.ache"
emit_diff "$T/ache-trim.ache"
printf 'fn main() { print(trim(1)) }\n' > "$T/ache-trimty.ache"
expect_fail 1 "trim(int) accepted" "$SEED" check "$T/ache-trimty.ache" 2>/dev/null
check_diff "$T/ache-trimty.ache"
printf 'fn main() { print(trim("a", "b")) }\n' > "$T/ache-trimarity.ache"
expect_fail 1 "trim arity accepted" "$SEED" check "$T/ache-trimarity.ache" 2>/dev/null
check_diff "$T/ache-trimarity.ache"
# deep nesting is a clean error in every recursive construct, never a
# crash: call arguments, array literals, index, match, lambda,
# assignment chains, else-if chains and blocks all count against the
# same budget, in the seed and the Ache-written front ends alike
deep_reject() {
    rc=0; "$SEED" parse "$1" > "$T/ache-deep.out" 2> "$T/ache-deep.err" || rc=$?
    [ $rc -eq 1 ] || { echo "FAIL deep parse rc=$rc: $1"; exit 1; }
    [ ! -s "$T/ache-deep.out" ] || { echo "FAIL deep parse wrote output: $1"; exit 1; }
    grep -q "nesting too deep" "$T/ache-deep.err" || { echo "FAIL deep parse message: $1"; exit 1; }
    rc=0; "$T/ache-parse" "$1" > "$T/ache-deep.out" 2> "$T/ache-deep.err" || rc=$?
    [ $rc -eq 1 ] || { echo "FAIL deep ache-parse rc=$rc: $1"; exit 1; }
    [ ! -s "$T/ache-deep.out" ] || { echo "FAIL deep ache-parse wrote output: $1"; exit 1; }
    check_diff "$1"
    emit_diff "$1"
}
{ printf 'fn f(x: int) -> int { return x }\nfn main() { print('
  i=0; while [ $i -lt 300 ]; do printf 'f('; i=$((i+1)); done; printf '1'
  i=0; while [ $i -lt 300 ]; do printf ')'; i=$((i+1)); done; printf ') }\n'; } > "$T/ache-deepcall.ache"
{ printf 'fn main() { let x = '
  i=0; while [ $i -lt 300 ]; do printf '['; i=$((i+1)); done; printf '1'
  i=0; while [ $i -lt 300 ]; do printf ']'; i=$((i+1)); done; printf ' print(1) }\n'; } > "$T/ache-deeparray.ache"
{ printf 'fn main() { let mut xs = [1] print('
  i=0; while [ $i -lt 300 ]; do printf 'xs['; i=$((i+1)); done; printf '0'
  i=0; while [ $i -lt 300 ]; do printf ']'; i=$((i+1)); done; printf ') }\n'; } > "$T/ache-deepindex.ache"
{ printf 'fn main() { print('
  i=0; while [ $i -lt 300 ]; do printf 'match 1 { _ => '; i=$((i+1)); done; printf '1'
  i=0; while [ $i -lt 300 ]; do printf ' }'; i=$((i+1)); done; printf ') }\n'; } > "$T/ache-deepmatch.ache"
{ printf 'fn main() { let f = '
  i=0; while [ $i -lt 300 ]; do printf '|x| '; i=$((i+1)); done; printf 'x print(1) }\n'; } > "$T/ache-deeplambda.ache"
{ printf 'fn main() { let mut a = 0 '
  i=0; while [ $i -lt 300 ]; do printf 'a = '; i=$((i+1)); done; printf '1 print(a) }\n'; } > "$T/ache-deepassign.ache"
{ printf 'fn main() { '
  i=0; while [ $i -lt 300 ]; do printf 'if false { print(0) } else '; i=$((i+1)); done
  printf '{ print(1) } }\n'; } > "$T/ache-deepelseif.ache"
{ printf 'fn main() { '
  i=0; while [ $i -lt 300 ]; do printf 'if true { '; i=$((i+1)); done; printf 'print(1)'
  i=0; while [ $i -lt 300 ]; do printf ' }'; i=$((i+1)); done; printf ' }\n'; } > "$T/ache-deepblock.ache"
{ printf 'struct P { x: int }\nfn main() { let p = P(1) print(p'
  i=0; while [ $i -lt 600 ]; do printf '.x'; i=$((i+1)); done; printf ') }\n'; } > "$T/ache-deepfield.ache"
{ printf 'fn main() { print(1'
  i=0; while [ $i -lt 600 ]; do printf '+1'; i=$((i+1)); done; printf ') }\n'; } > "$T/ache-deepbin.ache"
{ printf 'fn main() { print(1'
  i=0; while [ $i -lt 600 ]; do printf '?'; i=$((i+1)); done; printf ') }\n'; } > "$T/ache-deeptry.ache"
for f in "$T/ache-deepcall.ache" "$T/ache-deeparray.ache" \
         "$T/ache-deepfield.ache" "$T/ache-deepbin.ache" "$T/ache-deeptry.ache" \
         "$T/ache-deepindex.ache" "$T/ache-deepmatch.ache" \
         "$T/ache-deeplambda.ache" "$T/ache-deepassign.ache" \
         "$T/ache-deepelseif.ache" "$T/ache-deepblock.ache"; do
    deep_reject "$f"
done
# a left-deep chain in a global initializer is parsed iteratively,
# so it reaches check with a very deep tree: registration must not
# infer() it before check_expr's depth guard runs (that overflowed
# the C stack at ~150k terms). Clean rejection, seed and self alike.
{ printf 'let g = 1'; awk 'BEGIN { for (i = 0; i < 200000; i++) printf "+1" }'
  printf '\nfn main() { print(g) }\n'; } > "$T/ache-deepglobal.ache"
check_diff "$T/ache-deepglobal.ache"
emit_diff "$T/ache-deepglobal.ache"
rc=0; "$SEED" check "$T/ache-deepglobal.ache" > /dev/null 2> "$T/ache-deepglobal.err" || rc=$?
[ $rc -eq 1 ] && grep -q "nesting" "$T/ache-deepglobal.err" || { echo "FAIL deepglobal rc=$rc"; exit 1; }
# many shallow calls in sequence do not accumulate nesting
{ echo 'fn f(x: int) -> int { return x }'; echo 'fn main() {'
  i=0; while [ $i -lt 300 ]; do echo '    print(f(1))'; i=$((i+1)); done; echo '}'; } > "$T/ache-shallowcalls.ache"
"$SEED" check "$T/ache-shallowcalls.ache" > /dev/null
check_diff "$T/ache-shallowcalls.ache"
# CLI validation comes before any file access: an unknown command is
# reported as such even when the named file would not lex, a known
# command with the wrong arity is a usage error, and IO failures are
# exit 2 for every command including info/dump
rc=0; "$SEED" bogus "$T/ache-badesc.ache" > /dev/null 2> "$T/ache-cli.err" || rc=$?
[ $rc -eq 2 ] || { echo "FAIL unknown command rc=$rc"; exit 1; }
grep -q "unknown command bogus" "$T/ache-cli.err" || { echo "FAIL unknown command message"; exit 1; }
if grep -q "invalid escape" "$T/ache-cli.err"; then echo "FAIL unknown command lexed file first"; exit 1; fi
rc=0; "$SEED" pack examples/fib.ache > /dev/null 2> "$T/ache-cli.err" || rc=$?
[ $rc -eq 2 ] || { echo "FAIL pack arity rc=$rc"; exit 1; }
grep -q "^usage:" "$T/ache-cli.err" || { echo "FAIL pack arity message"; exit 1; }
rc=0; "$SEED" check examples/fib.ache extra > /dev/null 2>&1 || rc=$?
[ $rc -eq 2 ] || { echo "FAIL extra argument rc=$rc"; exit 1; }
# the self-hosted tools reject extra arguments the same way,
# instead of silently ignoring everything past the file
for tool in "$T/ache-lex" "$T/ache-parse" "$T/ache-check" "$T/ache-emit"; do
    rc=0; "$tool" examples/fib.ache extra > /dev/null 2> "$T/ache-cli.err" || rc=$?
    [ $rc -eq 2 ] || { echo "FAIL $tool extra argument rc=$rc"; exit 1; }
    grep -q "^usage:" "$T/ache-cli.err" || { echo "FAIL $tool extra argument message"; exit 1; }
    rc=0; "$tool" > /dev/null 2> "$T/ache-cli.err" || rc=$?
    [ $rc -eq 2 ] || { echo "FAIL $tool no argument rc=$rc"; exit 1; }
    grep -q "^usage:" "$T/ache-cli.err" || { echo "FAIL $tool no argument message"; exit 1; }
done
for cmd in lex parse check emit-c info dump; do
    rc=0; "$SEED" $cmd "$T/ache-no-such-file" > /dev/null 2>&1 || rc=$?
    [ $rc -eq 2 ] || { echo "FAIL $cmd missing file rc=$rc"; exit 1; }
done
rc=0; "$SEED" pack examples/fib.ache "$T/ache-no-such-dir/out.acheb" > /dev/null 2>&1 || rc=$?
[ $rc -eq 2 ] || { echo "FAIL pack unwritable output rc=$rc"; exit 1; }
"$SEED" --help > "$T/ache-cli.out" 2> "$T/ache-cli.err" || { echo "FAIL --help rc"; exit 1; }
grep -q "^usage:" "$T/ache-cli.out" || { echo "FAIL --help output"; exit 1; }
[ ! -s "$T/ache-cli.err" ] || { echo "FAIL --help wrote stderr"; exit 1; }
# --help/--version with extra arguments are usage errors, not
# "unknown command --help"; --version names the build on stdout
for flag in --help -h --version -V; do
    rc=0; "$SEED" $flag extra > "$T/ache-cli.out" 2> "$T/ache-cli.err" || rc=$?
    [ $rc -eq 2 ] && [ ! -s "$T/ache-cli.out" ] || { echo "FAIL $flag extra rc=$rc"; exit 1; }
    grep -q "^usage:" "$T/ache-cli.err" || { echo "FAIL $flag extra message"; exit 1; }
    if grep -q "unknown command" "$T/ache-cli.err"; then echo "FAIL $flag called unknown"; exit 1; fi
done
"$SEED" --version > "$T/ache-cli.out" 2> "$T/ache-cli.err" || { echo "FAIL --version rc"; exit 1; }
grep -Eq "^ache [0-9]+\.[0-9]+\.[0-9]+" "$T/ache-cli.out" || { echo "FAIL --version output"; cat "$T/ache-cli.out"; exit 1; }
[ ! -s "$T/ache-cli.err" ] || { echo "FAIL --version wrote stderr"; exit 1; }
rc=0; "$SEED" > /dev/null 2>&1 || rc=$?
[ $rc -eq 2 ] || { echo "FAIL no arguments rc=$rc"; exit 1; }
# pack refuses outputs that would destroy data: the input itself, a
# symlink, a directory; a pre-existing "<out>.tmp" file is not ours
# to truncate either
cp examples/fib.ache "$T/ache-packself.ache"
expect_fail 2 "pack onto input accepted" "$SEED" pack "$T/ache-packself.ache" "$T/ache-packself.ache" 2>/dev/null
diff examples/fib.ache "$T/ache-packself.ache"
printf 'keep me\n' > "$T/ache-packtarget.txt"
ln -sf "$T/ache-packtarget.txt" "$T/ache-packlink.acheb"
expect_fail 2 "pack onto symlink accepted" "$SEED" pack examples/fib.ache "$T/ache-packlink.acheb" 2>/dev/null
[ "$(cat "$T/ache-packtarget.txt")" = "keep me" ] || { echo "FAIL pack symlink target changed"; exit 1; }
expect_fail 2 "pack onto directory accepted" "$SEED" pack examples/fib.ache /tmp 2>/dev/null
printf 'not yours\n' > "$T/ache-packtmp.acheb.tmp"
"$SEED" pack examples/fib.ache "$T/ache-packtmp.acheb" > /dev/null
[ "$(cat "$T/ache-packtmp.acheb.tmp")" = "not yours" ] || { echo "FAIL pack clobbered .tmp file"; exit 1; }
"$SEED" info "$T/ache-packtmp.acheb" > /dev/null
# replacing an existing output keeps its permissions, never widens them
chmod 600 "$T/ache-packtmp.acheb"
"$SEED" pack examples/fib.ache "$T/ache-packtmp.acheb" > /dev/null
[ "$(stat -c %a "$T/ache-packtmp.acheb")" = "600" ] || { echo "FAIL pack widened output permissions"; exit 1; }
# map_keys builtin: every key once, sorted, so iteration is deterministic
printf 'fn main() { let mut counts = map_new() map_set(counts, "banana", 2) map_set(counts, "apple", 5) map_set(counts, "cherry", 1) map_set(counts, "apple", 7) print(join(map_keys(counts), ",")) for k in map_keys(counts) { print(k + "=" + str(map_get(counts, k))) } print(len(map_keys(map_new()))) }\n' > "$T/ache-mapkeys.ache"
"$SEED" emit-c "$T/ache-mapkeys.ache" > "$T/ache-mapkeys.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-mapkeys" "$T/ache-mapkeys.c"
[ "$("$T/ache-mapkeys")" = "apple,banana,cherry
apple=7
banana=2
cherry=1
0" ] || { echo "FAIL map_keys builtin"; exit 1; }
# the map hash is seeded per process, so precomputed colliding keys
# cannot force quadratic probing; observable behavior must not depend
# on the seed, and ACHE_HASH_SEED pins it for reproducibility
grep -q '/dev/urandom' "$T/ache-mapkeys.c" || { echo "FAIL map hash seed missing"; exit 1; }
[ "$(ACHE_HASH_SEED=1 "$T/ache-mapkeys")" = "$(ACHE_HASH_SEED=999999 "$T/ache-mapkeys")" ] || { echo "FAIL map behavior depends on hash seed"; exit 1; }
[ "$("$T/ache-mapkeys")" = "$("$T/ache-mapkeys")" ] || { echo "FAIL map behavior unstable across runs"; exit 1; }
check_diff "$T/ache-mapkeys.ache"
emit_diff "$T/ache-mapkeys.ache"
printf 'fn main() { print(map_keys(1)) }\n' > "$T/ache-mapkeysty.ache"
expect_fail 1 "map_keys(int) accepted" "$SEED" check "$T/ache-mapkeysty.ache" 2>/dev/null
check_diff "$T/ache-mapkeysty.ache"
printf 'fn main() { let mut m = map_new() print(map_keys(m, m)) }\n' > "$T/ache-mapkeysarity.ache"
expect_fail 1 "map_keys arity accepted" "$SEED" check "$T/ache-mapkeysarity.ache" 2>/dev/null
check_diff "$T/ache-mapkeysarity.ache"
# map growth across many doublings, then updating every existing key:
# updates must not lose entries or grow the map, and the old tables
# are freed on grow (the sum pins the values, map_len pins the count)
printf 'fn main() { let mut m = map_new() for i in 0..5000 { map_set(m, "k" + str(i), i) } for i in 0..5000 { map_set(m, "k" + str(i), i * 2) } let mut sum = 0 for i in 0..5000 { sum = sum + map_get(m, "k" + str(i)) } print(sum) print(map_len(m)) }\n' > "$T/ache-mapgrow.ache"
"$SEED" emit-c "$T/ache-mapgrow.ache" > "$T/ache-mapgrow.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-mapgrow" "$T/ache-mapgrow.c"
[ "$("$T/ache-mapgrow")" = "24995000
5000" ] || { echo "FAIL map grow/update"; exit 1; }
emit_diff "$T/ache-mapgrow.ache"
# match arms may return arrays and maps, not only scalars
printf 'fn main() { let x = 2 let ys = match x { 1 => [10, 20], _ => [30, 40, 50] } print(len(ys)) print(ys[2]) let ss = match x { 2 => ["a", "b"], _ => ["c"] } print(join(ss, "-")) let mut m = match x { 2 => map_new(), _ => map_new() } map_set(m, "k", 9) print(map_get(m, "k")) }\n' > "$T/ache-matcharr.ache"
"$SEED" emit-c "$T/ache-matcharr.ache" > "$T/ache-matcharr.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-matcharr" "$T/ache-matcharr.c"
[ "$("$T/ache-matcharr")" = "3
50
a-b
9" ] || { echo "FAIL match array/map result"; exit 1; }
check_diff "$T/ache-matcharr.ache"
emit_diff "$T/ache-matcharr.ache"
# join copies at an offset, never rescans the accumulated string
printf 'fn main() { let mut parts = split("", ",") for i in 0..1000 { push(parts, "ab") } let s = join(parts, "-") print(len(s)) print(slice(s, 0, 8)) print(slice(s, len(s) - 5, len(s))) print(join(split("", ","), "-") == "") }\n' > "$T/ache-join.ache"
"$SEED" emit-c "$T/ache-join.ache" > "$T/ache-join.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-join" "$T/ache-join.c"
[ "$("$T/ache-join")" = "2999
ab-ab-ab
ab-ab
1" ] || { echo "FAIL join builtin"; exit 1; }
check_diff "$T/ache-join.ache"
emit_diff "$T/ache-join.ache"
# arguments, array elements and index operands evaluate left to
# right, never in the C compiler's order: a read before a side
# effect sees the old value, nested calls keep their order, and
# map_set stores the value under the key evaluated before it
printf 'struct P { x: int, y: int }\nlet mut n = 0\nlet mut x = 10\nlet mut xs = [10, 20]\nfn next() -> int { n = n + 1 return n }\nfn pair(a: int, b: int) -> int { return a * 10 + b }\nfn bump() -> int { x = 99 return 1 }\nfn reseat() -> int { xs = [99, 99] return 0 }\nfn key() -> string { n = n + 1 return "k" + str(n) }\nfn main() { print(pair(next(), next())) let ys = [next(), next(), next()] print(ys[0] * 100 + ys[1] * 10 + ys[2]) print(pair(x, bump())) print(x) let p = P(next(), next()) print(p.x * 10 + p.y) print(pair(pair(next(), next()), next())) print(xs[reseat()]) let mut m = map_new() map_set(m, key(), next()) print(join(map_keys(m), ",")) print(map_get(m, "k11")) print(slice("abcdef", next() - 13, next() - 10)) }\n' > "$T/ache-argorder.ache"
"$SEED" emit-c "$T/ache-argorder.ache" > "$T/ache-argorder.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-argorder" "$T/ache-argorder.c"
[ "$("$T/ache-argorder")" = "12
345
101
99
67
900
10
k11
12
abcd" ] || { echo "FAIL argument evaluation order"; exit 1; }
check_diff "$T/ache-argorder.ache"
emit_diff "$T/ache-argorder.ache"
# binary operands evaluate left to right too; && and || still
# short-circuit, so the right side of a decided || never runs
printf 'let mut n = 0\nlet mut x = 10\nfn next() -> int { n = n + 1 return n }\nfn bump() -> int { x = 99 return 1 }\nfn word() -> string { n = n + 1 return str(n) }\nfn main() { print(x + bump()) print(next() * 10 + next()) print(word() + word()) print(next() < next()) print(x == bump()) print(next() / next()) print(true || bump() == 1) print(x) }\n' > "$T/ache-binorder.ache"
"$SEED" emit-c "$T/ache-binorder.ache" > "$T/ache-binorder.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-binorder" "$T/ache-binorder.c"
[ "$("$T/ache-binorder")" = "11
12
34
1
0
0
1
99" ] || { echo "FAIL binary operand evaluation order"; exit 1; }
check_diff "$T/ache-binorder.ache"
emit_diff "$T/ache-binorder.ache"
# a literal xor must compile under -Werror: bare 2LL ^ 1LL in the
# generated C trips gcc -Wxor-used-as-pow
printf 'let g = 2 ^ 1\nlet mut n = 0\nfn next() -> int { n = n + 1 return n }\nfn main() { print(2 ^ 1) print(5 ^ 3) print(g) print(-5 ^ 3) print(next() ^ next()) }\n' > "$T/ache-xorlit.ache"
"$SEED" emit-c "$T/ache-xorlit.ache" > "$T/ache-xorlit.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-xorlit" "$T/ache-xorlit.c"
[ "$("$T/ache-xorlit")" = "3
6
3
-8
3" ] || { echo "FAIL literal xor"; exit 1; }
check_diff "$T/ache-xorlit.ache"
emit_diff "$T/ache-xorlit.ache"
# legal Ache that looks like a C bug must still compile under
# -Werror: self-comparisons, a self-assignment and a baseless
# recursive function (dead until called) trip
# -Wtautological-compare, -Wself-assign (clang) and
# -Winfinite-recursion in the generated C
printf 'fn f(n: int) -> int { return f(n + 1) }\nfn main() { let mut x = 5 let b = true x = x print(x == x) print(x < x) print(b == b) print(x) print(1) }\n' > "$T/ache-selfcmp.ache"
"$SEED" emit-c "$T/ache-selfcmp.ache" > "$T/ache-selfcmp.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-selfcmp" "$T/ache-selfcmp.c"
[ "$("$T/ache-selfcmp")" = "1
0
1
5
1" ] || { echo "FAIL self-comparison"; exit 1; }
check_diff "$T/ache-selfcmp.ache"
emit_diff "$T/ache-selfcmp.ache"
# a constant out-of-bounds byte_at/slice is a runtime trap, not
# a compile error: inlined into main, the C compiler can prove
# the access out of bounds and -Werror array-bounds would
# reject generated C for a program check accepted
printf 'fn main() { print(byte_at("ab", 5)) }\n' > "$T/ache-oob1.ache"
"$SEED" emit-c "$T/ache-oob1.ache" > "$T/ache-oob1.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-oob1" "$T/ache-oob1.c"
rc=0; err=$($TO "$T/ache-oob1" 2>&1 >/dev/null) || rc=$?
[ $rc -eq 1 ] && [ "$err" = "byte index out of bounds" ] || { echo "FAIL const byte_at oob rc=$rc err=$err"; exit 1; }
emit_diff "$T/ache-oob1.ache"
printf 'fn main() { print(slice("ab", 0, 5)) }\n' > "$T/ache-oob2.ache"
"$SEED" emit-c "$T/ache-oob2.ache" > "$T/ache-oob2.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-oob2" "$T/ache-oob2.c"
rc=0; err=$($TO "$T/ache-oob2" 2>&1 >/dev/null) || rc=$?
[ $rc -eq 1 ] && [ "$err" = "slice out of bounds" ] || { echo "FAIL const slice oob rc=$rc err=$err"; exit 1; }
emit_diff "$T/ache-oob2.ache"
# str_float is the shortest string that parses back to the same
# float; parse_float is strict (no hex, no underscores, no partial
# parses) and reports bad input as NaN, detectable with x != x
printf 'fn main() { print(str_float(0.1)) print(str_float(1.5)) print(str_float(100.0)) print(str_float(0.0001)) print(str_float(0.00001)) print(str_float(123456789.25)) print(parse_float("2.5") + parse_float(" .5e2 ")) print(str_float(parse_float("1e16"))) print(str_float(parse_float("-0.0"))) print(str_float(parse_float("inf"))) print(str_float(parse_float("-inf"))) print(str_float(parse_float("nan"))) let a = parse_float("1_0") print(a != a) let b = parse_float("0x10") print(b != b) let c = parse_float("1e") print(c != c) let d = parse_float("") print(d != d) print(str_float(parse_float("1e999"))) print(parse_float(str_float(0.1)) == 0.1) }\n' > "$T/ache-floats.ache"
"$SEED" emit-c "$T/ache-floats.ache" > "$T/ache-floats.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-floats" "$T/ache-floats.c"
[ "$("$T/ache-floats")" = "0.1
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
check_diff "$T/ache-floats.ache"
emit_diff "$T/ache-floats.ache"
# powers of two have an asymmetric round-trip interval: the
# nearest 16-digit decimal misses it, the neighbour one last-digit
# step away lands inside, so 17 digits would not be shortest
printf 'fn main() { print(str_float(7.120236347223045e-307)) print(str_float(-7.120236347223045e-307)) print(str_float(5.858190679279809e-244)) print(parse_float(str_float(7.120236347223045e-307)) == 7.120236347223045e-307) }\n' > "$T/ache-floatpow2.ache"
"$SEED" emit-c "$T/ache-floatpow2.ache" > "$T/ache-floatpow2.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-floatpow2" "$T/ache-floatpow2.c"
[ "$("$T/ache-floatpow2")" = "7.120236347223045e-307
-7.120236347223045e-307
5.858190679279809e-244
1" ] || { echo "FAIL str_float power of two"; "$T/ache-floatpow2"; exit 1; }
emit_diff "$T/ache-floatpow2.ache"
# print and eprint keep their order when both streams land in
# one file: stdout is fully buffered there, stderr is not, so
# eprint flushes stdout before writing
printf 'fn main() { print("out1") eprint("err1") print("out2") eprint(42) }\n' > "$T/ache-eprintorder.ache"
"$SEED" emit-c "$T/ache-eprintorder.ache" > "$T/ache-eprintorder.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-eprintorder" "$T/ache-eprintorder.c"
"$T/ache-eprintorder" > "$T/ache-eprintorder.out" 2>&1
[ "$(cat "$T/ache-eprintorder.out")" = "out1
err1
out2
42" ] || { echo "FAIL print/eprint order"; cat "$T/ache-eprintorder.out"; exit 1; }
emit_diff "$T/ache-eprintorder.ache"
# parse_int is strict like parse_float: surrounding whitespace and a
# sign are fine, anything else traps instead of silently returning a
# partial or saturated value; parse_float accepts +inf like -inf
printf 'fn main() { print(parse_int("42")) print(parse_int(" -7 ")) print(parse_int("+8")) print(parse_int("9223372036854775807")) print(parse_int("-9223372036854775808")) print(parse_int("00012")) print(str_float(parse_float("+inf"))) }\n' > "$T/ache-parseint.ache"
"$SEED" emit-c "$T/ache-parseint.ache" > "$T/ache-parseint.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-parseint" "$T/ache-parseint.c"
[ "$("$T/ache-parseint")" = "42
-7
8
9223372036854775807
-9223372036854775808
12
inf" ] || { echo "FAIL parse_int valid"; exit 1; }
check_diff "$T/ache-parseint.ache"
emit_diff "$T/ache-parseint.ache"
for bad_int in '' 'abc' '42abc' '0x10' '1_0' '4 2' '-' '+' '9223372036854775808' '-9223372036854775809' '99999999999999999999999'; do
    printf 'fn main() { print(parse_int("%s")) }\n' "$bad_int" > "$T/ache-parseint.ache"
    "$SEED" emit-c "$T/ache-parseint.ache" > "$T/ache-parseint.c"
    cc -O2 -Wall -Wextra -Werror -o "$T/ache-parseint" "$T/ache-parseint.c"
    rc=0; err=$("$T/ache-parseint" 2>&1 >/dev/null) || rc=$?
    [ $rc -eq 1 ] || { echo "FAIL parse_int($bad_int) rc=$rc"; exit 1; }
    case "$err" in "parse_int: "*) ;; *) echo "FAIL parse_int($bad_int) err=$err"; exit 1;; esac
done
printf 'fn main() { print(str_float(1)) }\n' > "$T/ache-strfloatty.ache"
expect_fail 1 "str_float(int) accepted" "$SEED" check "$T/ache-strfloatty.ache" 2>/dev/null
check_diff "$T/ache-strfloatty.ache"
printf 'fn main() { print(parse_float(1.5)) }\n' > "$T/ache-parsefloatty.ache"
expect_fail 1 "parse_float(float) accepted" "$SEED" check "$T/ache-parsefloatty.ache" 2>/dev/null
check_diff "$T/ache-parsefloatty.ache"
printf 'fn main() { print(parse_float("1", "2")) }\n' > "$T/ache-parsefloatarity.ache"
expect_fail 1 "parse_float arity accepted" "$SEED" check "$T/ache-parsefloatarity.ache" 2>/dev/null
check_diff "$T/ache-parsefloatarity.ache"
# a trapping literal operand still sequences: the left trap fires
# before the right side runs, and a struct assignment expression
# keeps its type name when it becomes a sequenced argument
printf 'fn t(n: int) -> int { print(n) return n }\nfn add2(a: int, b: int) -> int { return a + b }\nfn main() { print(add2(1 / 0, t(2))) }\n' > "$T/ache-traporder.ache"
"$SEED" emit-c "$T/ache-traporder.ache" > "$T/ache-traporder.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-traporder" "$T/ache-traporder.c"
expect_fail 1 "trap order ran" "$T/ache-traporder" > "$T/ache-traporder.out" 2> "$T/ache-traporder.err"
[ ! -s "$T/ache-traporder.out" ] || { echo "FAIL right side ran before left trap"; exit 1; }
grep -q "division by zero" "$T/ache-traporder.err" || { echo "FAIL trap order message"; exit 1; }
emit_diff "$T/ache-traporder.ache"
printf 'struct Point { x: int, y: int }\nlet mut n = 0\nfn next() -> int { n = n + 1 return n }\nfn take(p: Point, k: int) -> int { return p.x * 10 + p.y + k }\nfn main() { let mut q = Point(0, 0) let p = Point(3, 4) print(take(q = p, next())) print(take(match next() { 2 => q = Point(5, 6), _ => Point(9, 9) }, next())) }\n' > "$T/ache-assignarg.ache"
"$SEED" emit-c "$T/ache-assignarg.ache" > "$T/ache-assignarg.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-assignarg" "$T/ache-assignarg.c"
[ "$("$T/ache-assignarg")" = "35
59" ] || { echo "FAIL struct assignment argument"; exit 1; }
check_diff "$T/ache-assignarg.ache"
emit_diff "$T/ache-assignarg.ache"
# fields builtin: split on any run of whitespace, no empty pieces
printf '%s\n' 'fn main() { print(join(fields("  alpha  beta\tgamma\n delta  "), ",")) print(len(fields(""))) print(len(fields("   \t\n "))) print(join(fields("solo"), ",")) let mut ws = fields("a b") push(ws, "c") print(join(ws, "-")) }' > "$T/ache-fields.ache"
"$SEED" emit-c "$T/ache-fields.ache" > "$T/ache-fields.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-fields" "$T/ache-fields.c"
[ "$("$T/ache-fields")" = "alpha,beta,gamma,delta
0
0
solo
a-b-c" ] || { echo "FAIL fields builtin"; exit 1; }
check_diff "$T/ache-fields.ache"
emit_diff "$T/ache-fields.ache"
printf 'fn main() { print(fields(1)) }\n' > "$T/ache-fieldsty.ache"
expect_fail 1 "fields(int) accepted" "$SEED" check "$T/ache-fieldsty.ache" 2>/dev/null
check_diff "$T/ache-fieldsty.ache"
printf 'fn main() { print(fields("a", "b")) }\n' > "$T/ache-fieldsarity.ache"
expect_fail 1 "fields arity accepted" "$SEED" check "$T/ache-fieldsarity.ache" 2>/dev/null
check_diff "$T/ache-fieldsarity.ache"
printf 'fn fields(s: string) -> int { return 1 }\nfn main() { print(fields("a")) }\n' > "$T/ache-fieldsreserved.ache"
expect_fail 1 "fields redefinition accepted" "$SEED" check "$T/ache-fieldsreserved.ache" 2>/dev/null
check_diff "$T/ache-fieldsreserved.ache"
# for over an array snapshots the length at entry: pushing inside the
# body does not extend the iteration (and cannot make it endless)
printf 'fn main() { let mut xs = [1, 2, 3] let mut n = 0 for x in xs { n += 1 push(xs, 9) } print(n) print(len(xs)) let mut ws = ["a", "b"] let mut m = 0 for w in ws { m += 1 push(ws, "z") } print(m) print(len(ws)) for x in xs { print(x) } }\n' > "$T/ache-forsnap.ache"
"$SEED" emit-c "$T/ache-forsnap.ache" > "$T/ache-forsnap.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-forsnap" "$T/ache-forsnap.c"
[ "$("$T/ache-forsnap")" = "3
6
2
4
1
2
3
9
9
9" ] || { echo "FAIL for length snapshot"; exit 1; }
check_diff "$T/ache-forsnap.ache"
emit_diff "$T/ache-forsnap.ache"
# env_get/env_has: missing reads as "" without trapping; env_has
# distinguishes missing from set-but-empty
printf 'fn main() { print(env_get("ACHE_TEST_SET")) print(env_has("ACHE_TEST_SET")) print(len(env_get("ACHE_TEST_EMPTY"))) print(env_has("ACHE_TEST_EMPTY")) print(len(env_get("ACHE_TEST_MISSING_XYZ"))) print(env_has("ACHE_TEST_MISSING_XYZ")) }\n' > "$T/ache-env.ache"
"$SEED" emit-c "$T/ache-env.ache" > "$T/ache-env.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-env" "$T/ache-env.c"
[ "$(ACHE_TEST_SET=hello ACHE_TEST_EMPTY= "$T/ache-env")" = "hello
1
0
1
0
0" ] || { echo "FAIL env builtins"; exit 1; }
check_diff "$T/ache-env.ache"
emit_diff "$T/ache-env.ache"
reject "env_get int arg" 'fn main() { print(env_get(1)) }'
check_diff "$T/ache-reject.ache"
reject "env_has arity" 'fn main() { print(env_has("A", "B")) }'
check_diff "$T/ache-reject.ache"
reject "env_get redefinition" 'fn env_get(s: string) -> string { return s } fn main() { print(env_get("A")) }'
check_diff "$T/ache-reject.ache"
# append_file: creates, then appends without truncating; failure is
# false, not a trap (same contract as write_file)
printf 'fn main() { print(write_file("'"$T"'/ache-append.txt", "one\\n")) print(append_file("'"$T"'/ache-append.txt", "two\\n")) print(append_file("'"$T"'/ache-append.txt", "three\\n")) print(read_file("'"$T"'/ache-append.txt")) print(append_file("'"$T"'/ache-no-such-dir/x.txt", "x")) }\n' > "$T/ache-append.ache"
"$SEED" emit-c "$T/ache-append.ache" > "$T/ache-append.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-append" "$T/ache-append.c"
[ "$("$T/ache-append")" = "1
1
1
one
two
three

0" ] || { echo "FAIL append_file builtin"; exit 1; }
check_diff "$T/ache-append.ache"
emit_diff "$T/ache-append.ache"
reject "append_file int arg" 'fn main() { print(append_file("/tmp/x", 1)) }'
check_diff "$T/ache-reject.ache"
reject "append_file arity" 'fn main() { print(append_file("/tmp/x")) }'
check_diff "$T/ache-reject.ache"
reject "append_file redefinition" 'fn append_file(p: string, d: string) -> bool { return true } fn main() { print(append_file("a", "b")) }'
check_diff "$T/ache-reject.ache"
# write_bytes: binary output strings cannot hold (NUL included);
# IO failure is false like write_file, an empty array writes an
# empty file. make_executable adds execute bits and reports a
# missing file as false.
printf 'fn main() { print(write_bytes("'"$T"'/ache-bytes.bin", [0, 1, 255, 65, 0, 10])) print(write_bytes("'"$T"'/ache-no-such-dir/x.bin", [1])) print(write_bytes("'"$T"'/ache-empty.bin", [])) print(write_file("'"$T"'/ache-script.sh", "#!/bin/sh\\necho from-script\\n")) print(make_executable("'"$T"'/ache-script.sh")) print(make_executable("'"$T"'/ache-no-such-file")) }\n' > "$T/ache-bytes.ache"
"$SEED" emit-c "$T/ache-bytes.ache" > "$T/ache-bytes.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-bytes" "$T/ache-bytes.c"
[ "$("$T/ache-bytes")" = "1
0
1
1
1
0" ] || { echo "FAIL write_bytes/make_executable builtin"; exit 1; }
[ "$(od -An -tu1 "$T/ache-bytes.bin" | tr -s ' ')" = " 0 1 255 65 0 10" ] || { echo "FAIL write_bytes content"; exit 1; }
[ ! -s "$T/ache-empty.bin" ] || { echo "FAIL write_bytes empty"; exit 1; }
[ "$("$T/ache-script.sh")" = "from-script" ] || { echo "FAIL make_executable did not chmod +x"; exit 1; }
check_diff "$T/ache-bytes.ache"
emit_diff "$T/ache-bytes.ache"
# a byte outside 0..255 is a program bug: it traps before the file
# is touched, so the previous content survives
printf 'fn main() { print(write_file("'"$T"'/ache-bytes-keep.bin", "keep")) print(write_bytes("'"$T"'/ache-bytes-keep.bin", [65, 256])) }\n' > "$T/ache-bytes-bad.ache"
"$SEED" emit-c "$T/ache-bytes-bad.ache" > "$T/ache-bytes-bad.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-bytes-bad" "$T/ache-bytes-bad.c"
rc=0; "$T/ache-bytes-bad" > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL write_bytes bad byte rc=$rc"; exit 1; }
[ "$(cat "$T/ache-bytes-keep.bin")" = "keep" ] || { echo "FAIL write_bytes bad byte truncated file"; exit 1; }
emit_diff "$T/ache-bytes-bad.ache"
reject "write_bytes string arg" 'fn main() { print(write_bytes("/tmp/x", "abc")) }'
check_diff "$T/ache-reject.ache"
reject "write_bytes arity" 'fn main() { print(write_bytes("/tmp/x")) }'
check_diff "$T/ache-reject.ache"
reject "write_bytes redefinition" 'fn write_bytes(p: string, b: int) -> bool { return true } fn main() { print(write_bytes("a", [1])) }'
check_diff "$T/ache-reject.ache"
reject "make_executable int arg" 'fn main() { print(make_executable(1)) }'
check_diff "$T/ache-reject.ache"
reject "make_executable arity" 'fn main() { print(make_executable("a", "b")) }'
check_diff "$T/ache-reject.ache"
reject "make_executable redefinition" 'fn make_executable(p: string) -> bool { return true } fn main() { print(make_executable("a")) }'
check_diff "$T/ache-reject.ache"
# sort: int array in place, ascending; duplicates, negatives and
# near-int64 extremes (comparator must not subtract); empty and
# single-element arrays are no-ops; aliases see the sorted order
printf 'fn main() { let mut xs = [5, -1, 3, 3, 0, 9223372036854775807 - 1, -9223372036854775807] sort(xs) for x in xs { print(x) } let mut empty = [] sort(empty) print(len(empty)) let mut one = [42] sort(one) print(one[0]) let mut ys = [3, 1, 2] let zs = ys sort(ys) print(zs[0]) print(zs[2]) }\n' > "$T/ache-sort.ache"
"$SEED" emit-c "$T/ache-sort.ache" > "$T/ache-sort.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-sort" "$T/ache-sort.c"
[ "$("$T/ache-sort")" = "-9223372036854775807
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
check_diff "$T/ache-sort.ache"
emit_diff "$T/ache-sort.ache"
reject "sort string array" 'fn main() { let mut xs = ["b", "a"] sort(xs) }'
check_diff "$T/ache-reject.ache"
reject "sort immutable" 'fn main() { let xs = [2, 1] sort(xs) }'
check_diff "$T/ache-reject.ache"
reject "sort temporary" 'fn main() { sort([2, 1]) }'
check_diff "$T/ache-reject.ache"
reject "sort arity" 'fn main() { let mut xs = [2, 1] sort(xs, xs) }'
check_diff "$T/ache-reject.ache"
reject "sort int arg" 'fn main() { let mut x = 1 sort(x) }'
check_diff "$T/ache-reject.ache"
reject "sort redefinition" 'fn sort(xs: int) { } fn main() { }'
check_diff "$T/ache-reject.ache"
reject "sort is void" 'fn main() { let mut xs = [2, 1] print(sort(xs)) }'
check_diff "$T/ache-reject.ache"
# read_line keeps the trailing newline so an empty line ("\n") is
# distinct from EOF (""); read_stdin takes the rest. NUL traps.
printf 'fn main() { let a = read_line() print(len(a)) print(a) let b = read_line() print(len(b)) let c = read_stdin() print(len(c)) print(c) print(len(read_line())) }\n' > "$T/ache-stdin.ache"
"$SEED" emit-c "$T/ache-stdin.ache" > "$T/ache-stdin.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-stdin" "$T/ache-stdin.c"
[ "$(printf 'hello\n\nlast-no-newline' | "$T/ache-stdin")" = "6
hello

1
15
last-no-newline
0" ] || { echo "FAIL read_line/read_stdin"; exit 1; }
[ "$(printf '' | "$T/ache-stdin")" = "0

0
0

0" ] || { echo "FAIL read_line EOF"; exit 1; }
rc=0; printf 'a\0b\n' | "$T/ache-stdin" > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL read_line NUL rc=$rc"; exit 1; }
# /dev/stdin, /dev/stdout, /dev/stderr name the standard streams:
# read_file("/dev/stdin") continues where read_line stopped instead
# of skipping its buffer, and write_file("/dev/stdout") interleaves
# with print instead of overwriting it when redirected. The wrong
# direction is refused: writing /dev/stdin must not truncate the
# input file, reading /dev/stdout is an IO error.
printf 'fn main() { let a = read_line() print(a) let rest = read_file("/dev/stdin") print(len(rest)) print(rest) }\n' > "$T/ache-alias-in.ache"
"$SEED" emit-c "$T/ache-alias-in.ache" > "$T/ache-alias-in.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-alias-in" "$T/ache-alias-in.c"
[ "$(printf 'line1\nrest-here\n' | "$T/ache-alias-in")" = "line1

10
rest-here" ] || { echo "FAIL read_file /dev/stdin after read_line"; exit 1; }
printf 'fn main() { print("first") print(write_file("/dev/stdout", "second\\n")) print(append_file("/dev/stderr", "to-err\\n")) print(write_bytes("/dev/stdout", [116, 104, 105, 114, 100, 10])) print("fourth") }\n' > "$T/ache-alias-out.ache"
"$SEED" emit-c "$T/ache-alias-out.ache" > "$T/ache-alias-out.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-alias-out" "$T/ache-alias-out.c"
"$T/ache-alias-out" > "$T/ache-alias-out.txt" 2> "$T/ache-alias-err.txt"
[ "$(cat "$T/ache-alias-out.txt")" = "first
second
1
1
third
1
fourth" ] || { echo "FAIL write_file /dev/stdout interleave"; cat "$T/ache-alias-out.txt"; exit 1; }
[ "$(cat "$T/ache-alias-err.txt")" = "to-err" ] || { echo "FAIL append_file /dev/stderr"; exit 1; }
# writing /dev/stderr flushes stdout first (like eprint), so the
# two keep program order when redirected to one file
printf 'fn main() { print("first") print(write_file("/dev/stderr", "second\\n")) print("third") }\n' > "$T/ache-alias-order.ache"
"$SEED" emit-c "$T/ache-alias-order.ache" > "$T/ache-alias-order.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-alias-order" "$T/ache-alias-order.c"
"$T/ache-alias-order" > "$T/ache-alias-order.txt" 2>&1
[ "$(cat "$T/ache-alias-order.txt")" = "first
second
1
third" ] || { echo "FAIL write_file /dev/stderr order"; cat "$T/ache-alias-order.txt"; exit 1; }
printf 'keep-me\n' > "$T/ache-alias-keep.txt"
printf 'fn main() { print(write_file("/dev/stdin", "boom")) print(append_file("/dev/stdin", "boom")) print(write_bytes("/dev/stdin", [66])) }\n' > "$T/ache-alias-wrong.ache"
"$SEED" emit-c "$T/ache-alias-wrong.ache" > "$T/ache-alias-wrong.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-alias-wrong" "$T/ache-alias-wrong.c"
[ "$("$T/ache-alias-wrong" < "$T/ache-alias-keep.txt")" = "0
0
0" ] || { echo "FAIL write /dev/stdin refused"; exit 1; }
[ "$(cat "$T/ache-alias-keep.txt")" = "keep-me" ] || { echo "FAIL write /dev/stdin truncated input"; exit 1; }
printf 'fn main() { print(read_file("/dev/stdout")) }\n' > "$T/ache-alias-rdout.ache"
"$SEED" emit-c "$T/ache-alias-rdout.ache" > "$T/ache-alias-rdout.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-alias-rdout" "$T/ache-alias-rdout.c"
expect_fail 2 "read_file /dev/stdout" "$T/ache-alias-rdout" > "$T/ache-alias-rdout.txt" 2>/dev/null
# On a terminal, Ctrl-D ends one read_line; it must not poison later
# reads (EOF flag cleared). Needs a pty, so drive it with python3
# when available: lengths must come out 4, 0, 4.
if command -v python3 > /dev/null 2>&1; then
printf 'fn main() { print(len(read_line())) print(len(read_line())) print(len(read_line())) }\n' > "$T/ache-tty.ache"
"$SEED" emit-c "$T/ache-tty.ache" > "$T/ache-tty.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-tty" "$T/ache-tty.c"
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
    os.execv(os.environ["T"] + "/ache-tty", [os.environ["T"] + "/ache-tty"])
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
check_diff "$T/ache-stdin.ache"
emit_diff "$T/ache-stdin.ache"
reject "read_line arity" 'fn main() { print(read_line(1)) }'
check_diff "$T/ache-reject.ache"
reject "read_stdin arity" 'fn main() { print(read_stdin("x")) }'
check_diff "$T/ache-reject.ache"
reject "read_line redefinition" 'fn read_line() -> string { return "" } fn main() { print(read_line()) }'
check_diff "$T/ache-reject.ache"
# list_dir: names sorted bytewise, dotfiles in, "." and ".." out,
# empty directory is an empty array, a missing one traps.
rm -rf "$T/ache-dirtest" && mkdir -p "$T/ache-dirtest/sub"
touch "$T/ache-dirtest/b.txt" "$T/ache-dirtest/a.txt" "$T/ache-dirtest/.hidden"
printf 'fn main() { print(join(list_dir("'"$T"'/ache-dirtest"), ",")) print(len(list_dir("'"$T"'/ache-dirtest/sub"))) }\n' > "$T/ache-listdir.ache"
"$SEED" emit-c "$T/ache-listdir.ache" > "$T/ache-listdir.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-listdir" "$T/ache-listdir.c"
[ "$("$T/ache-listdir")" = ".hidden,a.txt,b.txt,sub
0" ] || { echo "FAIL list_dir"; exit 1; }
printf 'fn main() { print(len(list_dir("'"$T"'/ache-no-such-dir-xyz"))) }\n' > "$T/ache-listdir.ache"
"$SEED" emit-c "$T/ache-listdir.ache" > "$T/ache-listdir.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-listdir" "$T/ache-listdir.c"
rc=0; err=$("$T/ache-listdir" 2>&1 >/dev/null) || rc=$?
[ $rc -eq 2 ] && [ "$err" = "cannot open directory $T/ache-no-such-dir-xyz" ] || { echo "FAIL list_dir missing rc=$rc err=$err"; exit 1; }
printf 'fn main() { print(join(list_dir("'"$T"'/ache-dirtest"), ",")) }\n' > "$T/ache-listdir.ache"
check_diff "$T/ache-listdir.ache"
emit_diff "$T/ache-listdir.ache"
reject "list_dir arity" 'fn main() { print(len(list_dir())) }'
check_diff "$T/ache-reject.ache"
reject "list_dir type" 'fn main() { print(len(list_dir(1))) }'
check_diff "$T/ache-reject.ache"
reject "list_dir redefinition" 'fn list_dir(p: string) -> int { return 0 } fn main() { print(1) }'
check_diff "$T/ache-reject.ache"
# path_join/path_dir/path_base: pure '/' string ops, no "." or ".."
# normalization, join is not a sandbox (absolute second arg wins).
printf 'fn main() { print("[" + path_join("a", "b") + "]") print("[" + path_join("a//", "b") + "]") print("[" + path_join("/", "b") + "]") print("[" + path_join("a", "/b") + "]") print("[" + path_join("", "b") + "]") print("[" + path_join("a", "") + "]") print("[" + path_join("", "") + "]") print("[" + path_dir("a/b.txt") + "]") print("[" + path_dir("b.txt") + "]") print("[" + path_dir("/b.txt") + "]") print("[" + path_dir("a/b/") + "]") print("[" + path_dir("a//b") + "]") print("[" + path_dir("/") + "]") print("[" + path_dir("") + "]") print("[" + path_base("a/b.txt") + "]") print("[" + path_base("a/b/") + "]") print("[" + path_base("/") + "]") print("[" + path_base("") + "]") }\n' > "$T/ache-path.ache"
"$SEED" emit-c "$T/ache-path.ache" > "$T/ache-path.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-path" "$T/ache-path.c"
[ "$("$T/ache-path")" = "[a/b]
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
check_diff "$T/ache-path.ache"
emit_diff "$T/ache-path.ache"
reject "path_join arity" 'fn main() { print(path_join("a")) }'
check_diff "$T/ache-reject.ache"
reject "path_dir type" 'fn main() { print(path_dir(1)) }'
check_diff "$T/ache-reject.ache"
reject "path_base redefinition" 'fn path_base(p: string) -> string { return p } fn main() { print(1) }'
check_diff "$T/ache-reject.ache"
# path_ext keeps the dot; leading dots of the base are not an
# extension and a dot in a directory part does not count.
printf 'fn main() { print("[" + path_ext("a/b.tar.gz") + "]") print("[" + path_stem("a/b.tar.gz") + "]") print("[" + path_ext(".gitignore") + "]") print("[" + path_stem(".gitignore") + "]") print("[" + path_ext("a/.hidden.txt") + "]") print("[" + path_stem("a/.hidden.txt") + "]") print("[" + path_ext("b.") + "]") print("[" + path_stem("b.") + "]") print("[" + path_ext("a.b/c") + "]") print("[" + path_ext("..") + "]") print("[" + path_stem("..") + "]") print("[" + path_ext("/") + "]") print("[" + path_stem("a/b/") + "]") }\n' > "$T/ache-ext.ache"
"$SEED" emit-c "$T/ache-ext.ache" > "$T/ache-ext.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-ext" "$T/ache-ext.c"
[ "$("$T/ache-ext")" = "[.gz]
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
check_diff "$T/ache-ext.ache"
emit_diff "$T/ache-ext.ache"
reject "path_ext arity" 'fn main() { print(path_ext("a", "b")) }'
check_diff "$T/ache-reject.ache"
reject "path_stem type" 'fn main() { print(path_stem(1)) }'
check_diff "$T/ache-reject.ache"
reject "path_ext redefinition" 'fn path_ext(p: string) -> string { return p } fn main() { print(1) }'
check_diff "$T/ache-reject.ache"
# to_bytes/from_bytes: string <-> byte array roundtrip, empty string,
# high bytes, and a pushed byte; from_bytes traps on 0 (a string
# cannot hold NUL, like chr) and on values outside 1..255.
printf 'fn main() { let bs = to_bytes("Hi") print(len(bs)) print(bs[0]) print(bs[1]) print(from_bytes(bs)) print(len(to_bytes(""))) print("[" + from_bytes([]) + "]") let hi = to_bytes(chr(200) + chr(255)) print(hi[0]) print(hi[1]) print(len(from_bytes(hi))) let mut grown = to_bytes("A") push(grown, 66) print(from_bytes(grown)) }\n' > "$T/ache-tobytes.ache"
"$SEED" emit-c "$T/ache-tobytes.ache" > "$T/ache-tobytes.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-tobytes" "$T/ache-tobytes.c"
[ "$("$T/ache-tobytes")" = "2
72
105
Hi
0
[]
200
255
2
AB" ] || { echo "FAIL to_bytes/from_bytes"; exit 1; }
check_diff "$T/ache-tobytes.ache"
emit_diff "$T/ache-tobytes.ache"
for bad in 'fn main() { print(from_bytes([65, 0, 66])) }' 'fn main() { print(from_bytes([256])) }' 'fn main() { print(from_bytes([-1])) }'; do
    printf '%s\n' "$bad" > "$T/ache-tobytesbad.ache"
    "$SEED" emit-c "$T/ache-tobytesbad.ache" > "$T/ache-tobytesbad.c"
    cc -O2 -Wall -Wextra -Werror -o "$T/ache-tobytesbad" "$T/ache-tobytesbad.c"
    expect_fail 1 "from_bytes trap: $bad" "$T/ache-tobytesbad" 2>/dev/null
done
reject "to_bytes arity" 'fn main() { print(len(to_bytes("a", "b"))) }'
check_diff "$T/ache-reject.ache"
reject "from_bytes type" 'fn main() { print(from_bytes("ab")) }'
check_diff "$T/ache-reject.ache"
reject "to_bytes redefinition" 'fn to_bytes(s: string) -> int { return 1 } fn main() { print(1) }'
check_diff "$T/ache-reject.ache"
# file_exists/is_dir: stat-based probes, false (never a trap) for a
# missing path; a directory exists and is_dir, a file exists only.
mkdir -p "$T/ache-probe-dir"
printf 'x' > "$T/ache-probe-dir/f.txt"
printf 'fn main() { print(file_exists("'"$T"'/ache-probe-dir/f.txt")) print(is_dir("'"$T"'/ache-probe-dir/f.txt")) print(file_exists("'"$T"'/ache-probe-dir")) print(is_dir("'"$T"'/ache-probe-dir")) print(file_exists("'"$T"'/ache-no-such-path-xyz")) print(is_dir("'"$T"'/ache-no-such-path-xyz")) print(file_exists("")) }\n' > "$T/ache-probe.ache"
"$SEED" emit-c "$T/ache-probe.ache" > "$T/ache-probe.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-probe" "$T/ache-probe.c"
[ "$("$T/ache-probe")" = "1
0
1
1
0
0
0" ] || { echo "FAIL file_exists/is_dir"; exit 1; }
check_diff "$T/ache-probe.ache"
emit_diff "$T/ache-probe.ache"
reject "is_dir type" 'fn main() { print(is_dir(1)) }'
check_diff "$T/ache-reject.ache"
reject "file_exists redefinition" 'fn file_exists(p: string) -> bool { return true } fn main() { print(1) }'
check_diff "$T/ache-reject.ache"
# is_file: regular files only; a directory, a fifo, a missing path,
# and a broken symlink are false, a symlink to a file is true.
rm -rf "$T/ache-isfile"
mkdir -p "$T/ache-isfile"
printf 'x' > "$T/ache-isfile/f.txt"
mkfifo "$T/ache-isfile/pipe"
ln -s "$T/ache-isfile/f.txt" "$T/ache-isfile/link"
ln -s "$T/ache-isfile/gone.txt" "$T/ache-isfile/broken"
printf 'fn main() { print(is_file("'"$T"'/ache-isfile/f.txt")) print(is_file("'"$T"'/ache-isfile")) print(is_file("'"$T"'/ache-isfile/pipe")) print(is_file("'"$T"'/ache-isfile/link")) print(is_file("'"$T"'/ache-isfile/broken")) print(is_file("'"$T"'/ache-no-such-path-xyz")) print(is_file("")) }\n' > "$T/ache-isfile.ache"
"$SEED" emit-c "$T/ache-isfile.ache" > "$T/ache-isfile.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-isfile-bin" "$T/ache-isfile.c"
[ "$("$T/ache-isfile-bin")" = "1
0
0
1
0
0
0" ] || { echo "FAIL is_file"; exit 1; }
check_diff "$T/ache-isfile.ache"
emit_diff "$T/ache-isfile.ache"
reject "is_file type" 'fn main() { print(is_file(1)) }'
check_diff "$T/ache-reject.ache"
reject "is_file redefinition" 'fn is_file(p: string) -> bool { return true } fn main() { print(1) }'
check_diff "$T/ache-reject.ache"
# file_size: byte size of a regular file (empty file is 0, symlink
# follows to the target size); -1, never a trap, for a directory, a
# fifo, a broken symlink, a missing path, and the empty path.
printf 'hello' > "$T/ache-isfile/five.txt"
: > "$T/ache-isfile/empty.txt"
printf 'fn main() { print(file_size("'"$T"'/ache-isfile/five.txt")) print(file_size("'"$T"'/ache-isfile/empty.txt")) print(file_size("'"$T"'/ache-isfile/link")) print(file_size("'"$T"'/ache-isfile")) print(file_size("'"$T"'/ache-isfile/pipe")) print(file_size("'"$T"'/ache-isfile/broken")) print(file_size("'"$T"'/ache-no-such-path-xyz")) print(file_size("")) }\n' > "$T/ache-fsize.ache"
"$SEED" emit-c "$T/ache-fsize.ache" > "$T/ache-fsize.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-fsize-bin" "$T/ache-fsize.c"
[ "$("$T/ache-fsize-bin")" = "5
0
1
-1
-1
-1
-1
-1" ] || { echo "FAIL file_size"; exit 1; }
check_diff "$T/ache-fsize.ache"
emit_diff "$T/ache-fsize.ache"
reject "file_size type" 'fn main() { print(file_size(1)) }'
check_diff "$T/ache-reject.ache"
reject "file_size redefinition" 'fn file_size(p: string) -> int { return 1 } fn main() { print(1) }'
check_diff "$T/ache-reject.ache"
# A local binding may not shadow a builtin name (let, parameter, for
# variable, match bind): a call to that name always dispatches to the
# builtin, so the binding would silently not be what is called. The
# same rule globals and functions already had.
reject "let shadows builtin" 'fn main() { let mkdir = 1 print(mkdir) }'
check_diff "$T/ache-reject.ache"
reject "param shadows builtin" 'fn f(len: int) -> int { return len } fn main() { print(f(3)) }'
check_diff "$T/ache-reject.ache"
reject "for shadows builtin" 'fn main() { for print in 0..2 { print(print) } }'
check_diff "$T/ache-reject.ache"
reject "match bind shadows builtin" 'enum E { A(int), B } fn main() { let e = E.A(1) print(match e { E.A(str) => str, E.B => 0 }) }'
check_diff "$T/ache-reject.ache"
# A struct is constructed by calling its name, so a struct named like
# a builtin could never be constructed; an enum is constructed
# through field access, so an enum name may be a builtin.
reject "struct shadows builtin" 'struct len { x: int } fn main() { print(1) }'
check_diff "$T/ache-reject.ache"
# A primitive type name always means the primitive in an annotation,
# so no struct or enum may take one either.
reject "struct named int" 'struct int { x: int } fn main() { print(1) }'
check_diff "$T/ache-reject.ache"
reject "enum named string" 'enum string { A } fn main() { print(1) }'
check_diff "$T/ache-reject.ache"
reject "struct named bool" 'struct bool { x: int } fn main() { print(1) }'
check_diff "$T/ache-reject.ache"
reject "enum named float" 'enum float { A B } fn main() { print(1) }'
check_diff "$T/ache-reject.ache"
printf 'enum len { A(int), B } fn main() { let e = len.A(7) print(match e { len.A(v) => v, len.B => 0 }) print(len("abc")) }\n' > "$T/ache-enum-builtin.ache"
check_diff "$T/ache-enum-builtin.ache"
emit_diff "$T/ache-enum-builtin.ache"
"$SEED" emit-c "$T/ache-enum-builtin.ache" > "$T/ache-enum-builtin.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-enum-builtin" "$T/ache-enum-builtin.c"
[ "$("$T/ache-enum-builtin")" = "7
3" ] || { echo "FAIL enum named like a builtin"; exit 1; }
# mkdir/remove_file: single level, false (never a trap) when the
# directory exists, the parent is missing, the path is missing, or
# remove_file is aimed at a directory; a symlink is unlinked itself,
# its target stays.
rm -rf "$T/ache-fsops" "$T/ache-fsops-link"
printf 'keep' > "$T/ache-fsops-target.txt"
ln -s "$T/ache-fsops-target.txt" "$T/ache-fsops-link"
printf 'fn main() { print(mkdir("'"$T"'/ache-fsops")) print(mkdir("'"$T"'/ache-fsops")) print(mkdir("'"$T"'/ache-fsops/a/b")) print(is_dir("'"$T"'/ache-fsops")) print(write_file("'"$T"'/ache-fsops/f.txt", "x")) print(remove_file("'"$T"'/ache-fsops")) print(remove_file("'"$T"'/ache-fsops/f.txt")) print(remove_file("'"$T"'/ache-fsops/f.txt")) print(remove_file("'"$T"'/ache-fsops-link")) print(read_file("'"$T"'/ache-fsops-target.txt")) print(mkdir("")) print(remove_file("")) }\n' > "$T/ache-fsops.ache"
"$SEED" emit-c "$T/ache-fsops.ache" > "$T/ache-fsops.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-fsops-bin" "$T/ache-fsops.c"
[ "$("$T/ache-fsops-bin")" = "1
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
[ -d "$T/ache-fsops" ] && [ ! -e "$T/ache-fsops-link" ] || { echo "FAIL mkdir/remove_file state"; exit 1; }
check_diff "$T/ache-fsops.ache"
emit_diff "$T/ache-fsops.ache"
reject "mkdir type" 'fn main() { print(mkdir(1)) }'
check_diff "$T/ache-reject.ache"
reject "remove_file redefinition" 'fn remove_file(p: string) -> bool { return true } fn main() { print(1) }'
check_diff "$T/ache-reject.ache"
# rename_file: moves a file, atomically replaces an existing
# destination file, refuses a directory source or destination, and
# moves a symlink itself (even a broken one) without following it.
# Missing source and empty paths are false, never a trap.
rm -rf "$T/ache-rename" "$T/ache-rename-link" "$T/ache-rename-broken"
mkdir -p "$T/ache-rename/sub"
printf 'old' > "$T/ache-rename/a.txt"
printf 'victim' > "$T/ache-rename/b.txt"
ln -s "$T/ache-rename/b.txt" "$T/ache-rename-link"
ln -s "$T/ache-rename/no-such-target" "$T/ache-rename-broken"
printf 'fn main() { print(rename_file("'"$T"'/ache-rename/a.txt", "'"$T"'/ache-rename/b.txt")) print(read_file("'"$T"'/ache-rename/b.txt")) print(file_exists("'"$T"'/ache-rename/a.txt")) print(rename_file("'"$T"'/ache-rename/sub", "'"$T"'/ache-rename/sub2")) print(is_dir("'"$T"'/ache-rename/sub")) print(rename_file("'"$T"'/ache-rename/b.txt", "'"$T"'/ache-rename/sub")) print(rename_file("'"$T"'/ache-rename-link", "'"$T"'/ache-rename/link2")) print(read_file("'"$T"'/ache-rename/link2")) print(rename_file("'"$T"'/ache-rename-broken", "'"$T"'/ache-rename/broken2")) print(remove_file("'"$T"'/ache-rename/broken2")) print(rename_file("'"$T"'/ache-rename/missing.txt", "'"$T"'/ache-rename/c.txt")) print(rename_file("", "'"$T"'/ache-rename/c.txt")) print(rename_file("'"$T"'/ache-rename/b.txt", "")) }\n' > "$T/ache-rename.ache"
"$SEED" emit-c "$T/ache-rename.ache" > "$T/ache-rename.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-rename-bin" "$T/ache-rename.c"
[ "$("$T/ache-rename-bin")" = "1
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
[ -L "$T/ache-rename/link2" ] && [ ! -e "$T/ache-rename-link" ] || { echo "FAIL rename_file symlink state"; exit 1; }
check_diff "$T/ache-rename.ache"
emit_diff "$T/ache-rename.ache"
reject "rename_file type" 'fn main() { print(rename_file("a", 1)) }'
check_diff "$T/ache-reject.ache"
reject "rename_file arity" 'fn main() { print(rename_file("a")) }'
check_diff "$T/ache-reject.ache"
reject "rename_file redefinition" 'fn rename_file(a: string, b: string) -> bool { return true } fn main() { print(1) }'
check_diff "$T/ache-reject.ache"
# now_ms is wall-clock epoch ms; monotonic_ms never goes backwards;
# sleep_ms waits at least roughly the requested time (lower bound
# only, scheduling may overshoot) and traps on a negative duration.
printf 'fn main() { print(now_ms() > 1700000000000) let a = monotonic_ms() sleep_ms(20) let b = monotonic_ms() print(b >= a) print(b - a >= 10) }\n' > "$T/ache-time.ache"
"$SEED" emit-c "$T/ache-time.ache" > "$T/ache-time.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-time" "$T/ache-time.c"
[ "$("$T/ache-time")" = "1
1
1" ] || { echo "FAIL time builtins"; exit 1; }
check_diff "$T/ache-time.ache"
emit_diff "$T/ache-time.ache"
printf 'fn main() { sleep_ms(-1) }\n' > "$T/ache-sleepneg.ache"
"$SEED" emit-c "$T/ache-sleepneg.ache" > "$T/ache-sleepneg.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-sleepneg" "$T/ache-sleepneg.c"
rc=0; "$T/ache-sleepneg" > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL sleep_ms negative rc=$rc"; exit 1; }
reject "now_ms arity" 'fn main() { print(now_ms(1)) }'
check_diff "$T/ache-reject.ache"
reject "sleep_ms type" 'fn main() { sleep_ms("x") }'
check_diff "$T/ache-reject.ache"
reject "sleep_ms is void" 'fn main() { print(sleep_ms(0)) }'
check_diff "$T/ache-reject.ache"
reject "monotonic_ms redefinition" 'fn monotonic_ms() -> int { return 0 } fn main() { }'
check_diff "$T/ache-reject.ache"
# abs/min/max are polymorphic over int and float: the result type is
# the argument type, float NaN propagates, abs(INT64_MIN) traps
# instead of wrapping, and abs(-0.0) is +0.0.
printf 'fn main() { print(abs(-7)) print(abs(7)) print(abs(-2.5)) print(abs(-0.0)) print(min(3, 9)) print(max(3, 9)) print(min(2.5, 1.5)) print(max(2.5, 1.5)) let nan = 0.0 / 0.0 print(min(nan, 1.0) != min(nan, 1.0)) print(max(1.0, nan) != max(1.0, nan)) print(abs(nan) != abs(nan)) }\n' > "$T/ache-absminmax.ache"
"$SEED" emit-c "$T/ache-absminmax.ache" > "$T/ache-absminmax.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-absminmax" "$T/ache-absminmax.c"
[ "$("$T/ache-absminmax")" = "7
7
2.5
0
3
9
1.5
2.5
1
1
1" ] || { echo "FAIL abs/min/max"; "$T/ache-absminmax"; exit 1; }
check_diff "$T/ache-absminmax.ache"
emit_diff "$T/ache-absminmax.ache"
# float min/max keep the signed zero: -0.0 is the minimum and 0.0
# the maximum of the two zeros, in either argument order
printf 'fn main() { print(str_float(min(-0.0, 0.0))) print(str_float(min(0.0, -0.0))) print(str_float(max(-0.0, 0.0))) print(str_float(max(0.0, -0.0))) print(str_float(min(-0.0, -0.0))) print(str_float(max(0.0, 0.0))) }\n' > "$T/ache-minmaxzero.ache"
"$SEED" emit-c "$T/ache-minmaxzero.ache" > "$T/ache-minmaxzero.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-minmaxzero" "$T/ache-minmaxzero.c"
[ "$("$T/ache-minmaxzero")" = "-0.0
-0.0
0.0
0.0
-0.0
0.0" ] || { echo "FAIL min/max signed zero"; "$T/ache-minmaxzero"; exit 1; }
check_diff "$T/ache-minmaxzero.ache"
emit_diff "$T/ache-minmaxzero.ache"
printf 'fn main() { print(abs(-9223372036854775807 - 1)) }\n' > "$T/ache-absmin.ache"
"$SEED" emit-c "$T/ache-absmin.ache" > "$T/ache-absmin.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-absmin" "$T/ache-absmin.c"
rc=0; "$T/ache-absmin" > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL abs INT64_MIN rc=$rc"; exit 1; }
reject "abs string" 'fn main() { print(abs("x")) }'
check_diff "$T/ache-reject.ache"
reject "abs arity" 'fn main() { print(abs(1, 2)) }'
check_diff "$T/ache-reject.ache"
reject "min mixed types" 'fn main() { print(min(1, 2.0)) }'
check_diff "$T/ache-reject.ache"
reject "max string" 'fn main() { print(max("a", "b")) }'
check_diff "$T/ache-reject.ache"
reject "abs redefinition" 'fn abs(x: int) -> int { return x } fn main() { }'
check_diff "$T/ache-reject.ache"
# sort_strings sorts a string array in place in byte order;
# reverse reverses either array kind in place. Both need a mutable
# place, like sort.
printf 'fn main() { let mut ws = ["pear", "Apple", "apple", "pear", ""] sort_strings(ws) print(join(ws, "|")) let mut one = ["x"] sort_strings(one) print(join(one, "|")) let mut xs = [1, 2, 3, 4] reverse(xs) print(xs[0]) print(xs[3]) let mut ys = [1, 2, 3] reverse(ys) print(ys[0]) print(ys[1]) print(ys[2]) reverse(ws) print(join(ws, "|")) }\n' > "$T/ache-sortrev.ache"
"$SEED" emit-c "$T/ache-sortrev.ache" > "$T/ache-sortrev.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-sortrev" "$T/ache-sortrev.c"
[ "$("$T/ache-sortrev")" = "|Apple|apple|pear|pear
x
4
1
3
2
1
pear|pear|apple|Apple|" ] || { echo "FAIL sort_strings/reverse"; "$T/ache-sortrev"; exit 1; }
check_diff "$T/ache-sortrev.ache"
emit_diff "$T/ache-sortrev.ache"
reject "sort_strings int array" 'fn main() { let mut xs = [2, 1] sort_strings(xs) }'
check_diff "$T/ache-reject.ache"
reject "sort_strings immutable" 'fn main() { let ws = ["b", "a"] sort_strings(ws) }'
check_diff "$T/ache-reject.ache"
reject "reverse immutable" 'fn main() { let xs = [1, 2] reverse(xs) }'
check_diff "$T/ache-reject.ache"
reject "reverse string" 'fn main() { let mut s = "ab" reverse(s) }'
check_diff "$T/ache-reject.ache"
reject "reverse is void" 'fn main() { let mut xs = [1] print(reverse(xs)) }'
check_diff "$T/ache-reject.ache"
reject "sort_strings redefinition" 'fn sort_strings(xs: int) { } fn main() { }'
check_diff "$T/ache-reject.ache"
# pop removes and returns the last element of either array kind;
# the element type follows the array, and an empty array traps
# like an out-of-bounds index. It needs a mutable place, like push.
printf 'fn main() { let mut xs = [1, 2, 3] print(pop(xs)) print(len(xs)) print(pop(xs) + pop(xs)) push(xs, 9) print(pop(xs)) let mut ws = ["a", "b"] print(pop(ws)) print(join(ws, "|")) let mut one = [7] print(pop(one)) print(len(one)) }\n' > "$T/ache-pop.ache"
"$SEED" emit-c "$T/ache-pop.ache" > "$T/ache-pop.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-pop" "$T/ache-pop.c"
[ "$("$T/ache-pop")" = "3
2
3
9
b
a
7
0" ] || { echo "FAIL pop"; "$T/ache-pop"; exit 1; }
check_diff "$T/ache-pop.ache"
emit_diff "$T/ache-pop.ache"
printf 'fn main() { let mut xs = [1] print(pop(xs)) print(pop(xs)) }\n' > "$T/ache-pop-empty.ache"
"$SEED" emit-c "$T/ache-pop-empty.ache" > "$T/ache-pop-empty.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-pop-empty" "$T/ache-pop-empty.c"
if "$T/ache-pop-empty" > /dev/null 2> "$T/ache-pop-empty.err"; then echo "FAIL pop empty ran"; exit 1; fi
grep -q "pop from empty array" "$T/ache-pop-empty.err" || { echo "FAIL pop empty message"; exit 1; }
emit_diff "$T/ache-pop-empty.ache"
reject "pop immutable" 'fn main() { let xs = [1, 2] print(pop(xs)) }'
check_diff "$T/ache-reject.ache"
reject "pop string" 'fn main() { let mut s = "ab" print(pop(s)) }'
check_diff "$T/ache-reject.ache"
reject "pop arity" 'fn main() { let mut xs = [1] print(pop(xs, xs)) }'
check_diff "$T/ache-reject.ache"
reject "pop redefinition" 'fn pop(xs: int) -> int { return xs } fn main() { }'
check_diff "$T/ache-reject.ache"
# remove_at removes and returns element i of either array kind,
# shifting the tail left; the element type follows the array and
# an out-of-bounds index traps like a plain index. Mutable only.
printf 'fn main() { let mut xs = [10, 20, 30, 40] print(remove_at(xs, 1)) print(len(xs)) print(xs[0] + xs[1] + xs[2]) print(remove_at(xs, 0)) print(remove_at(xs, len(xs) - 1)) print(len(xs)) let mut ws = ["a", "b", "c"] print(remove_at(ws, 2)) print(join(ws, "|")) let mut ys = [1, 2, 3] print(remove_at(ys, pop(ys) - 3)) print(len(ys)) }\n' > "$T/ache-remove-at.ache"
"$SEED" emit-c "$T/ache-remove-at.ache" > "$T/ache-remove-at.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-remove-at" "$T/ache-remove-at.c"
[ "$("$T/ache-remove-at")" = "20
3
80
10
40
1
c
a|b
1
1" ] || { echo "FAIL remove_at"; "$T/ache-remove-at"; exit 1; }
check_diff "$T/ache-remove-at.ache"
emit_diff "$T/ache-remove-at.ache"
printf 'fn main() { let mut xs = [1, 2] print(remove_at(xs, 2)) }\n' > "$T/ache-remove-at-oob.ache"
"$SEED" emit-c "$T/ache-remove-at-oob.ache" > "$T/ache-remove-at-oob.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-remove-at-oob" "$T/ache-remove-at-oob.c"
if "$T/ache-remove-at-oob" > /dev/null 2> "$T/ache-remove-at-oob.err"; then echo "FAIL remove_at oob ran"; exit 1; fi
grep -q "index out of bounds: 2 (len 2)" "$T/ache-remove-at-oob.err" || { echo "FAIL remove_at oob message"; exit 1; }
emit_diff "$T/ache-remove-at-oob.ache"
printf 'fn main() { let mut xs = [1, 2] print(remove_at(xs, 0 - 1)) }\n' > "$T/ache-remove-at-neg.ache"
"$SEED" emit-c "$T/ache-remove-at-neg.ache" > "$T/ache-remove-at-neg.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-remove-at-neg" "$T/ache-remove-at-neg.c"
if "$T/ache-remove-at-neg" > /dev/null 2>&1; then echo "FAIL remove_at negative ran"; exit 1; fi
emit_diff "$T/ache-remove-at-neg.ache"
reject "remove_at immutable" 'fn main() { let xs = [1, 2] print(remove_at(xs, 0)) }'
check_diff "$T/ache-reject.ache"
reject "remove_at string" 'fn main() { let mut s = "ab" print(remove_at(s, 0)) }'
check_diff "$T/ache-reject.ache"
reject "remove_at index type" 'fn main() { let mut xs = [1] print(remove_at(xs, "0")) }'
check_diff "$T/ache-reject.ache"
reject "remove_at arity" 'fn main() { let mut xs = [1] print(remove_at(xs)) }'
check_diff "$T/ache-reject.ache"
reject "remove_at redefinition" 'fn remove_at(xs: int, i: int) -> int { return i } fn main() { }'
check_diff "$T/ache-reject.ache"
# insert puts a value at index i (0..len) in either array kind,
# shifting the tail right and growing past capacity; i == len
# appends and anything past it traps. Mutable place, like push.
printf 'fn main() { let mut xs = [10, 30] insert(xs, 1, 20) insert(xs, 0, 0) insert(xs, len(xs), 40) print(len(xs)) print(xs[0] + xs[1] + xs[2] + xs[3] + xs[4]) let mut ys = [1] let mut i = 0 while i < 20 { insert(ys, 0, i) i = i + 1 } print(len(ys)) print(ys[0]) print(ys[20]) let mut ws = ["a", "c"] insert(ws, 1, "b") print(join(ws, "|")) let mut zs = [5, 6, 7] insert(zs, 1, pop(zs)) print(zs[0] + zs[1] + zs[2]) print(len(zs)) }\n' > "$T/ache-insert.ache"
"$SEED" emit-c "$T/ache-insert.ache" > "$T/ache-insert.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-insert" "$T/ache-insert.c"
[ "$("$T/ache-insert")" = "5
100
21
19
1
a|b|c
18
3" ] || { echo "FAIL insert"; "$T/ache-insert"; exit 1; }
check_diff "$T/ache-insert.ache"
emit_diff "$T/ache-insert.ache"
printf 'fn main() { let mut xs = [1, 2] insert(xs, 3, 9) }\n' > "$T/ache-insert-oob.ache"
"$SEED" emit-c "$T/ache-insert-oob.ache" > "$T/ache-insert-oob.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-insert-oob" "$T/ache-insert-oob.c"
if "$T/ache-insert-oob" > /dev/null 2> "$T/ache-insert-oob.err"; then echo "FAIL insert oob ran"; exit 1; fi
grep -q "index out of bounds: 3 (len 2)" "$T/ache-insert-oob.err" || { echo "FAIL insert oob message"; exit 1; }
emit_diff "$T/ache-insert-oob.ache"
printf 'fn main() { let mut xs = [1, 2] insert(xs, 0 - 1, 9) }\n' > "$T/ache-insert-neg.ache"
"$SEED" emit-c "$T/ache-insert-neg.ache" > "$T/ache-insert-neg.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-insert-neg" "$T/ache-insert-neg.c"
if "$T/ache-insert-neg" > /dev/null 2>&1; then echo "FAIL insert negative ran"; exit 1; fi
emit_diff "$T/ache-insert-neg.ache"
# A huge constant index must still compile -Werror clean and trap
# at run time, not fail the C compile (gcc alloc-size analysis).
printf 'fn main() { let mut xs = [1] insert(xs, 9223372036854775807, 9) }\n' > "$T/ache-insert-huge.ache"
"$SEED" emit-c "$T/ache-insert-huge.ache" > "$T/ache-insert-huge.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-insert-huge" "$T/ache-insert-huge.c"
if "$T/ache-insert-huge" > /dev/null 2> "$T/ache-insert-huge.err"; then echo "FAIL insert huge ran"; exit 1; fi
grep -q "index out of bounds: 9223372036854775807 (len 1)" "$T/ache-insert-huge.err" || { echo "FAIL insert huge message"; exit 1; }
emit_diff "$T/ache-insert-huge.ache"
reject "insert immutable" 'fn main() { let xs = [1, 2] insert(xs, 0, 9) }'
check_diff "$T/ache-reject.ache"
reject "insert string" 'fn main() { let mut s = "ab" insert(s, 0, 9) }'
check_diff "$T/ache-reject.ache"
reject "insert index type" 'fn main() { let mut xs = [1] insert(xs, "0", 9) }'
check_diff "$T/ache-reject.ache"
reject "insert value type" 'fn main() { let mut xs = [1] insert(xs, 0, "9") }'
check_diff "$T/ache-reject.ache"
reject "insert string value type" 'fn main() { let mut ws = ["a"] insert(ws, 0, 9) }'
check_diff "$T/ache-reject.ache"
reject "insert arity" 'fn main() { let mut xs = [1] insert(xs, 0) }'
check_diff "$T/ache-reject.ache"
reject "insert is void" 'fn main() { let mut xs = [1] print(insert(xs, 0, 9)) }'
check_diff "$T/ache-reject.ache"
reject "insert redefinition" 'fn insert(xs: int, i: int, v: int) { } fn main() { }'
check_diff "$T/ache-reject.ache"
# clear empties either array kind but keeps it usable; the
# capacity stays, so refilling a reused buffer does not regrow.
printf 'fn main() { let mut xs = [1, 2, 3] clear(xs) print(len(xs)) push(xs, 9) print(xs[0]) clear(xs) clear(xs) print(len(xs)) let mut ws = ["a", "b"] clear(ws) print(len(ws)) push(ws, "z") print(join(ws, "|")) }\n' > "$T/ache-clear.ache"
"$SEED" emit-c "$T/ache-clear.ache" > "$T/ache-clear.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-clear" "$T/ache-clear.c"
[ "$("$T/ache-clear")" = "0
9
0
0
z" ] || { echo "FAIL clear"; "$T/ache-clear"; exit 1; }
check_diff "$T/ache-clear.ache"
emit_diff "$T/ache-clear.ache"
reject "clear immutable" 'fn main() { let xs = [1, 2] clear(xs) }'
check_diff "$T/ache-reject.ache"
reject "clear string" 'fn main() { let mut s = "ab" clear(s) }'
check_diff "$T/ache-reject.ache"
reject "clear arity" 'fn main() { let mut xs = [1] clear(xs, xs) }'
check_diff "$T/ache-reject.ache"
reject "clear is void" 'fn main() { let mut xs = [1] print(clear(xs)) }'
check_diff "$T/ache-reject.ache"
reject "clear redefinition" 'fn clear(xs: int) { } fn main() { }'
check_diff "$T/ache-reject.ache"
# truncate drops the tail past n in either array kind, keeping
# the array usable; n outside 0..len traps. Mutable place.
printf 'fn main() { let mut xs = [1, 2, 3, 4] truncate(xs, 2) print(len(xs)) print(xs[0] + xs[1]) truncate(xs, 2) print(len(xs)) push(xs, 9) print(xs[2]) truncate(xs, 0) print(len(xs)) let mut ws = ["a", "b", "c"] truncate(ws, 1) print(join(ws, "|")) let mut zs = [5, 6, 7] truncate(zs, pop(zs) - 5) print(len(zs)) print(zs[0] + zs[1]) }\n' > "$T/ache-truncate.ache"
"$SEED" emit-c "$T/ache-truncate.ache" > "$T/ache-truncate.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-truncate" "$T/ache-truncate.c"
[ "$("$T/ache-truncate")" = "2
3
2
9
0
a
2
11" ] || { echo "FAIL truncate"; "$T/ache-truncate"; exit 1; }
check_diff "$T/ache-truncate.ache"
emit_diff "$T/ache-truncate.ache"
printf 'fn main() { let mut xs = [1, 2] truncate(xs, 3) }\n' > "$T/ache-truncate-oob.ache"
"$SEED" emit-c "$T/ache-truncate-oob.ache" > "$T/ache-truncate-oob.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-truncate-oob" "$T/ache-truncate-oob.c"
if "$T/ache-truncate-oob" > /dev/null 2> "$T/ache-truncate-oob.err"; then echo "FAIL truncate oob ran"; exit 1; fi
grep -q "truncate out of bounds: 3 (len 2)" "$T/ache-truncate-oob.err" || { echo "FAIL truncate oob message"; exit 1; }
emit_diff "$T/ache-truncate-oob.ache"
printf 'fn main() { let mut xs = [1, 2] truncate(xs, 0 - 1) }\n' > "$T/ache-truncate-neg.ache"
"$SEED" emit-c "$T/ache-truncate-neg.ache" > "$T/ache-truncate-neg.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-truncate-neg" "$T/ache-truncate-neg.c"
if "$T/ache-truncate-neg" > /dev/null 2>&1; then echo "FAIL truncate negative ran"; exit 1; fi
emit_diff "$T/ache-truncate-neg.ache"
reject "truncate immutable" 'fn main() { let xs = [1, 2] truncate(xs, 1) }'
check_diff "$T/ache-reject.ache"
reject "truncate string" 'fn main() { let mut s = "ab" truncate(s, 1) }'
check_diff "$T/ache-reject.ache"
reject "truncate length type" 'fn main() { let mut xs = [1] truncate(xs, "1") }'
check_diff "$T/ache-reject.ache"
reject "truncate arity" 'fn main() { let mut xs = [1] truncate(xs) }'
check_diff "$T/ache-reject.ache"
reject "truncate is void" 'fn main() { let mut xs = [1] print(truncate(xs, 0)) }'
check_diff "$T/ache-reject.ache"
reject "truncate redefinition" 'fn truncate(xs: int, n: int) { } fn main() { }'
check_diff "$T/ache-reject.ache"
# swap exchanges two elements of either array kind; either
# index outside 0..len traps and i == j is a no-op. Mutable place.
printf 'fn main() { let mut xs = [10, 20, 30] swap(xs, 0, 2) print(xs[0]) print(xs[2]) swap(xs, 1, 1) print(xs[1]) let mut ws = ["a", "b", "c"] swap(ws, 0, 1) print(join(ws, "|")) let mut zs = [10, 20, 30, 40] swap(zs, 0, pop(zs) - 38) print(zs[0]) print(zs[2]) print(len(zs)) }\n' > "$T/ache-swap.ache"
"$SEED" emit-c "$T/ache-swap.ache" > "$T/ache-swap.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-swap" "$T/ache-swap.c"
[ "$("$T/ache-swap")" = "30
10
20
b|a|c
30
10
3" ] || { echo "FAIL swap"; "$T/ache-swap"; exit 1; }
check_diff "$T/ache-swap.ache"
emit_diff "$T/ache-swap.ache"
printf 'fn main() { let mut xs = [1, 2] swap(xs, 0, 2) }\n' > "$T/ache-swap-oob.ache"
"$SEED" emit-c "$T/ache-swap-oob.ache" > "$T/ache-swap-oob.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-swap-oob" "$T/ache-swap-oob.c"
if "$T/ache-swap-oob" > /dev/null 2> "$T/ache-swap-oob.err"; then echo "FAIL swap oob ran"; exit 1; fi
grep -q "index out of bounds: 2 (len 2)" "$T/ache-swap-oob.err" || { echo "FAIL swap oob message"; exit 1; }
emit_diff "$T/ache-swap-oob.ache"
printf 'fn main() { let mut xs = [1, 2] swap(xs, 0 - 1, 1) }\n' > "$T/ache-swap-neg.ache"
"$SEED" emit-c "$T/ache-swap-neg.ache" > "$T/ache-swap-neg.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-swap-neg" "$T/ache-swap-neg.c"
if "$T/ache-swap-neg" > /dev/null 2>&1; then echo "FAIL swap negative ran"; exit 1; fi
emit_diff "$T/ache-swap-neg.ache"
reject "swap immutable" 'fn main() { let xs = [1, 2] swap(xs, 0, 1) }'
check_diff "$T/ache-reject.ache"
reject "swap string" 'fn main() { let mut s = "ab" swap(s, 0, 1) }'
check_diff "$T/ache-reject.ache"
reject "swap index type" 'fn main() { let mut xs = [1] swap(xs, 0, "1") }'
check_diff "$T/ache-reject.ache"
reject "swap arity" 'fn main() { let mut xs = [1] swap(xs, 0) }'
check_diff "$T/ache-reject.ache"
reject "swap is void" 'fn main() { let mut xs = [1] print(swap(xs, 0, 0)) }'
check_diff "$T/ache-reject.ache"
reject "swap redefinition" 'fn swap(xs: int, i: int, j: int) { } fn main() { }'
check_diff "$T/ache-reject.ache"
# top-level symbol lookup is hash-indexed, not a scan per reference:
# 4000 functions called in reverse definition order (the worst case
# for a linear scan) check and emit well inside the timeout, and a
# duplicate hiding at the end is still caught
awk 'BEGIN { for (i = 0; i < 4000; i++) printf "fn f%d(x: int) -> int { return x + %d }\n", i, i;
             print "fn main() {";
             for (i = 3999; i >= 0; i--) printf "print(f%d(1))\n", i;
             print "}" }' > "$T/ache-manyfns.ache"
$TO "$SEED" check "$T/ache-manyfns.ache" > /dev/null
$TO "$SEED" emit-c "$T/ache-manyfns.ache" > /dev/null
{ cat "$T/ache-manyfns.ache"; echo 'fn f0(x: int) -> int { return x }'; } > "$T/ache-manyfns-dup.ache"
rc=0; "$SEED" check "$T/ache-manyfns-dup.ache" > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL duplicate fn among many rc=$rc"; exit 1; }
check_diff "$T/ache-manyfns.ache"
emit_diff "$T/ache-manyfns.ache"
# globals are looked up in the index, not copied into every scope:
# 4000 globals referenced in reverse order stay fast, and a local
# shadowing a global (then the global again after the block) works
awk 'BEGIN { for (i = 0; i < 4000; i++) printf "let g%d = %d\n", i, i;
             print "fn main() {";
             for (i = 3999; i >= 0; i--) printf "print(g%d)\n", i;
             print "}" }' > "$T/ache-manyglobals.ache"
$TO "$SEED" check "$T/ache-manyglobals.ache" > /dev/null
$TO "$SEED" emit-c "$T/ache-manyglobals.ache" > /dev/null
check_diff "$T/ache-manyglobals.ache"
emit_diff "$T/ache-manyglobals.ache"
# local lookup is hash-indexed, not a backwards scope scan per
# reference: 20000 locals referenced in declaration order (the
# worst case for a scan, which quadruples per doubling) check and
# emit well inside the timeout
awk 'BEGIN { print "fn main() {";
             for (i = 0; i < 20000; i++) printf "let v%d = %d\n", i, i;
             for (i = 0; i < 20000; i++) printf "print(v%d)\n", i;
             print "}" }' > "$T/ache-manylocals.ache"
$TO "$SEED" check "$T/ache-manylocals.ache" > /dev/null
$TO "$SEED" emit-c "$T/ache-manylocals.ache" > /dev/null
check_diff "$T/ache-manylocals.ache"
emit_diff "$T/ache-manylocals.ache"
# duplicate parameters are a hash set, not a rescan of the previous
# parameters per parameter: 20000 parameters stay fast, and a
# duplicate hiding at the end is still caught
awk 'BEGIN { printf "fn f(";
             for (i = 0; i < 20000; i++) printf "%sp%d: int", (i ? ", " : ""), i;
             print ") -> int { return p0 }";
             print "fn main() { print(1) }" }' > "$T/ache-manyparams.ache"
$TO "$SEED" check "$T/ache-manyparams.ache" > /dev/null
check_diff "$T/ache-manyparams.ache"
awk 'BEGIN { printf "fn f(";
             for (i = 0; i < 20000; i++) printf "%sp%d: int", (i ? ", " : ""), i;
             print ", p0: int) -> int { return p0 }";
             print "fn main() { print(1) }" }' > "$T/ache-manyparams-dup.ache"
rc=0; "$SEED" check "$T/ache-manyparams-dup.ache" > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL duplicate param among many rc=$rc"; exit 1; }
check_diff "$T/ache-manyparams-dup.ache"
# a match arm spelled with 200k leading zeros must not send the
# self-hosted pattern_key quadratic (chr-by-chr concat retained
# every prefix and never finished); it still duplicates 1
{ printf 'fn main() { print(match 1 { '; head -c 200000 /dev/zero | tr '\0' '0'; printf '1 => 1, _ => 0 }) }\n'; } > "$T/ache-patzeros.ache"
check_diff "$T/ache-patzeros.ache"
emit_diff "$T/ache-patzeros.ache"
{ printf 'fn main() { print(match 1 { '; head -c 200000 /dev/zero | tr '\0' '0'; printf '1 => 1, 1 => 2, _ => 0 }) }\n'; } > "$T/ache-patzeros-dup.ache"
rc=0; "$SEED" check "$T/ache-patzeros-dup.ache" > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL duplicate leading-zero arm rc=$rc"; exit 1; }
check_diff "$T/ache-patzeros-dup.ache"
# long numeric literals emit in bulk, not chr by chr: 200k float
# zeros and 200k hex leading zeros stay well inside the timeout
{ printf 'fn main() { print(1.'; head -c 200000 /dev/zero | tr '\0' '0'; printf ') }\n'; } > "$T/ache-floatzeros.ache"
emit_diff "$T/ache-floatzeros.ache"
{ printf 'fn main() { print(0x'; head -c 200000 /dev/zero | tr '\0' '0'; printf '1) }\n'; } > "$T/ache-hexzeros.ache"
emit_diff "$T/ache-hexzeros.ache"
printf 'struct P { x: int }\nlet mut counter = 1\nlet p = P(7)\nlet doubled = counter + p.x\nfn bump() -> int { counter += 1 return counter }\nfn main() { print(doubled) print(bump()) let counter = 100 print(counter) if true { let p = P(9) print(p.x) } print(p.x) print(counter) }\n' > "$T/ache-globalshadow.ache"
"$SEED" emit-c "$T/ache-globalshadow.ache" > "$T/ache-globalshadow.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-globalshadow" "$T/ache-globalshadow.c"
[ "$("$T/ache-globalshadow")" = "8
2
100
9
7
100" ] || { echo "FAIL global shadowing"; exit 1; }
check_diff "$T/ache-globalshadow.ache"
emit_diff "$T/ache-globalshadow.ache"
# ends_with completes the string predicate trio; an empty suffix
# matches, a longer suffix does not, comparison is case-sensitive.
# replace is non-overlapping left to right; an empty needle is a
# no-op, deleting and growing replacements both work
printf 'fn main() { print(ends_with("hello.ache", ".ache")) print(ends_with("hello", "")) print(ends_with("hi", "hello")) print(ends_with("hello", "hello")) print(ends_with("", "")) print(ends_with("Hello", "hello")) print(replace("aaa", "aa", "b")) print(replace("abc", "", "x")) print(replace("abc", "z", "x")) print(replace("a-b-c", "-", "")) print(replace("aaa", "a", "bb")) print(len(replace("hello world", "o", "0"))) print(replace("abab", "ab", "ba")) }\n' > "$T/ache-strpred.ache"
"$SEED" emit-c "$T/ache-strpred.ache" > "$T/ache-strpred.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-strpred" "$T/ache-strpred.c"
[ "$("$T/ache-strpred")" = "1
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
check_diff "$T/ache-strpred.ache"
emit_diff "$T/ache-strpred.ache"
reject "ends_with arity" 'fn main() { print(ends_with("a")) }'
check_diff "$T/ache-reject.ache"
reject "ends_with int arg" 'fn main() { print(ends_with("a", 1)) }'
check_diff "$T/ache-reject.ache"
reject "ends_with redefinition" 'fn ends_with(a: string, b: string) -> bool { return true } fn main() { }'
check_diff "$T/ache-reject.ache"
reject "replace arity" 'fn main() { print(replace("a", "b")) }'
check_diff "$T/ache-reject.ache"
reject "replace int arg" 'fn main() { print(replace("a", "b", 1)) }'
check_diff "$T/ache-reject.ache"
reject "replace redefinition" 'fn replace(a: string, b: string, c: string) -> string { return a } fn main() { }'
check_diff "$T/ache-reject.ache"
# index_of: byte index of the first hit (consistent with byte_at
# and slice), -1 when absent, 0 for an empty needle like contains
printf 'fn main() { print(index_of("hello world", "world")) print(index_of("hello", "z")) print(index_of("hello", "")) print(index_of("", "")) print(index_of("", "a")) print(index_of("aaa", "aa")) print(index_of("abcabc", "bc")) print(index_of("hello", "hello!")) print(slice("hello world", index_of("hello world", "world"), 11)) }\n' > "$T/ache-indexof.ache"
"$SEED" emit-c "$T/ache-indexof.ache" > "$T/ache-indexof.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-indexof" "$T/ache-indexof.c"
[ "$("$T/ache-indexof")" = "6
-1
0
0
-1
0
1
-1
world" ] || { echo "FAIL index_of"; exit 1; }
check_diff "$T/ache-indexof.ache"
emit_diff "$T/ache-indexof.ache"
reject "index_of arity" 'fn main() { print(index_of("a")) }'
check_diff "$T/ache-reject.ache"
reject "index_of int arg" 'fn main() { print(index_of("a", 1)) }'
check_diff "$T/ache-reject.ache"
reject "index_of redefinition" 'fn index_of(a: string, b: string) -> int { return 0 } fn main() { }'
check_diff "$T/ache-reject.ache"
# last_index_of: byte index of the last hit, -1 when absent or the
# needle is longer than the string, len(s) for an empty needle
# (mirroring index_of at 0); overlapping hits count
printf 'fn main() { print(last_index_of("hello world hello", "hello")) print(last_index_of("hello", "z")) print(last_index_of("hello", "")) print(last_index_of("", "")) print(last_index_of("", "a")) print(last_index_of("aaa", "aa")) print(last_index_of("abcabc", "bc")) print(last_index_of("hello", "hello!")) print(last_index_of("/a/b/c", "/")) print(slice("/a/b/c", last_index_of("/a/b/c", "/") + 1, 6)) }\n' > "$T/ache-lastindexof.ache"
"$SEED" emit-c "$T/ache-lastindexof.ache" > "$T/ache-lastindexof.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-lastindexof" "$T/ache-lastindexof.c"
[ "$("$T/ache-lastindexof")" = "12
-1
5
0
-1
1
4
-1
4
c" ] || { echo "FAIL last_index_of"; exit 1; }
check_diff "$T/ache-lastindexof.ache"
emit_diff "$T/ache-lastindexof.ache"
reject "last_index_of arity" 'fn main() { print(last_index_of("a")) }'
check_diff "$T/ache-reject.ache"
reject "last_index_of int arg" 'fn main() { print(last_index_of("a", 1)) }'
check_diff "$T/ache-reject.ache"
reject "last_index_of redefinition" 'fn last_index_of(a: string, b: string) -> int { return 0 } fn main() { }'
check_diff "$T/ache-reject.ache"
# index_of_from: first hit at or after start, -1 when absent;
# an empty needle matches at start (mirroring index_of at 0),
# and start at len(s) is valid while past it traps like slice
printf 'fn main() { print(index_of_from("abcabc", "bc", 0)) print(index_of_from("abcabc", "bc", 2)) print(index_of_from("abcabc", "bc", 5)) print(index_of_from("hello", "", 3)) print(index_of_from("hello", "", 5)) print(index_of_from("hello", "o", 5)) print(index_of_from("", "", 0)) print(index_of_from("aaa", "aa", 1)) print(index_of_from("aaa", "aa", 2)) }\n' > "$T/ache-indexfrom.ache"
"$SEED" emit-c "$T/ache-indexfrom.ache" > "$T/ache-indexfrom.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-indexfrom" "$T/ache-indexfrom.c"
[ "$("$T/ache-indexfrom")" = "1
4
-1
3
5
-1
0
1
-1" ] || { echo "FAIL index_of_from"; exit 1; }
check_diff "$T/ache-indexfrom.ache"
emit_diff "$T/ache-indexfrom.ache"
printf 'fn main() { print(index_of_from("hello", "l", len("hello") + 1)) }\n' > "$T/ache-indexfrom-oob.ache"
"$SEED" emit-c "$T/ache-indexfrom-oob.ache" > "$T/ache-indexfrom-oob.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-indexfrom-oob" "$T/ache-indexfrom-oob.c"
if "$T/ache-indexfrom-oob" > /dev/null 2> "$T/ache-indexfrom-oob.err"; then echo "FAIL index_of_from past end ran"; exit 1; fi
grep -q "index_of_from out of bounds" "$T/ache-indexfrom-oob.err" || { echo "FAIL index_of_from past end message"; exit 1; }
emit_diff "$T/ache-indexfrom-oob.ache"
printf 'fn main() { print(index_of_from("hello", "l", 0 - len("hello"))) }\n' > "$T/ache-indexfrom-neg.ache"
"$SEED" emit-c "$T/ache-indexfrom-neg.ache" > "$T/ache-indexfrom-neg.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-indexfrom-neg" "$T/ache-indexfrom-neg.c"
if "$T/ache-indexfrom-neg" > /dev/null 2> "$T/ache-indexfrom-neg.err"; then echo "FAIL index_of_from negative ran"; exit 1; fi
grep -q "index_of_from out of bounds" "$T/ache-indexfrom-neg.err" || { echo "FAIL index_of_from negative message"; exit 1; }
emit_diff "$T/ache-indexfrom-neg.ache"
reject "index_of_from arity" 'fn main() { print(index_of_from("a", "b")) }'
check_diff "$T/ache-reject.ache"
reject "index_of_from int arg" 'fn main() { print(index_of_from("a", 1, 0)) }'
check_diff "$T/ache-reject.ache"
reject "index_of_from string start" 'fn main() { print(index_of_from("a", "b", "c")) }'
check_diff "$T/ache-reject.ache"
reject "index_of_from redefinition" 'fn index_of_from(a: string, b: string, c: int) -> int { return 0 } fn main() { }'
check_diff "$T/ache-reject.ache"
# repetitive text must stay linear (KMP): rescanning from every
# start compares ~10^12 bytes here and blows the timeout
printf 'fn main() { let s = repeat("a", 4000000) print(last_index_of(s, repeat("a", 2000000) + "b")) print(last_index_of(s, repeat("a", 2000000))) }\n' > "$T/ache-lio-big.ache"
"$SEED" emit-c "$T/ache-lio-big.ache" > "$T/ache-lio-big.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-lio-big" "$T/ache-lio-big.c"
[ "$($TO "$T/ache-lio-big")" = "-1
2000000" ] || { echo "FAIL last_index_of repetitive"; exit 1; }
# the memchr skip between partial matches: a first byte that never
# occurs, one that stops occurring after the last hit, and partial
# matches that fall back to j == 0 mid-scan
printf 'fn main() { print(last_index_of("hello world", "zebra")) print(last_index_of("abcxxxxxx", "abc")) print(last_index_of("ababa", "aba")) print(last_index_of("aaaaabaaaaa", "aaab")) print(last_index_of("xyz", "y")) }\n' > "$T/ache-lio-skip.ache"
"$SEED" emit-c "$T/ache-lio-skip.ache" > "$T/ache-lio-skip.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-lio-skip" "$T/ache-lio-skip.c"
[ "$("$T/ache-lio-skip")" = "-1
0
2
2
1" ] || { echo "FAIL last_index_of skip"; "$T/ache-lio-skip"; exit 1; }
emit_diff "$T/ache-lio-skip.ache"
# count: non-overlapping occurrences left to right (like replace);
# an empty needle matches at every position, len(s) + 1 in all,
# mirroring index_of at 0 and last_index_of at len(s)
printf 'fn main() { print(count("hello world hello", "hello")) print(count("aaaa", "aa")) print(count("aaa", "aa")) print(count("hello", "z")) print(count("hello", "")) print(count("", "")) print(count("", "a")) print(count("abcabcabc", "abc")) print(count("a,b,c", ",")) }\n' > "$T/ache-count.ache"
"$SEED" emit-c "$T/ache-count.ache" > "$T/ache-count.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-count" "$T/ache-count.c"
[ "$("$T/ache-count")" = "2
2
1
0
6
1
0
3
2" ] || { echo "FAIL count"; exit 1; }
check_diff "$T/ache-count.ache"
emit_diff "$T/ache-count.ache"
reject "count arity" 'fn main() { print(count("a")) }'
check_diff "$T/ache-reject.ache"
reject "count int arg" 'fn main() { print(count("a", 1)) }'
check_diff "$T/ache-reject.ache"
reject "count redefinition" 'fn count(a: string, b: string) -> int { return 0 } fn main() { }'
check_diff "$T/ache-reject.ache"
# is_digit/is_alpha/is_space: ASCII byte predicates over int byte
# values; is_alpha is letters only (underscore is not alpha), and
# is_space is exactly the trim/fields set (space, tab, LF, CR) --
# vertical tab and form feed are not space here. Out-of-byte-range
# values are simply false, never a trap.
printf 'fn main() { print(is_digit(48)) print(is_digit(57)) print(is_digit(47)) print(is_digit(58)) print(is_alpha(65)) print(is_alpha(90)) print(is_alpha(97)) print(is_alpha(122)) print(is_alpha(95)) print(is_alpha(91)) print(is_space(32)) print(is_space(9)) print(is_space(10)) print(is_space(13)) print(is_space(11)) print(is_space(12)) print(is_digit(-1)) print(is_alpha(200)) print(is_space(0)) }\n' > "$T/ache-pred.ache"
"$SEED" emit-c "$T/ache-pred.ache" > "$T/ache-pred.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-pred" "$T/ache-pred.c"
[ "$("$T/ache-pred")" = "1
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
check_diff "$T/ache-pred.ache"
emit_diff "$T/ache-pred.ache"
reject "is_digit string arg" 'fn main() { print(is_digit("a")) }'
check_diff "$T/ache-reject.ache"
reject "is_alpha arity" 'fn main() { print(is_alpha(65, 66)) }'
check_diff "$T/ache-reject.ache"
reject "is_space redefinition" 'fn is_space(c: int) -> bool { return true } fn main() { }'
check_diff "$T/ache-reject.ache"
# is_nan/is_inf/is_finite classify floats without libm: exactly one
# of is_nan, is_inf, is_finite holds for any value, including the
# largest finite literal and both zeros
printf 'fn main() { let nan = 0.0 / 0.0 let inf = parse_float("inf") print(is_nan(nan)) print(is_nan(1.5)) print(is_nan(inf)) print(is_inf(inf)) print(is_inf(-inf)) print(is_inf(parse_float("1.7976931348623157e308"))) print(is_inf(0.0)) print(is_finite(1.5)) print(is_finite(-0.0)) print(is_finite(inf)) print(is_finite(nan)) print(is_finite(parse_float("5e-324"))) }\n' > "$T/ache-floatclass.ache"
"$SEED" emit-c "$T/ache-floatclass.ache" > "$T/ache-floatclass.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-floatclass" "$T/ache-floatclass.c"
[ "$("$T/ache-floatclass")" = "1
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
1" ] || { echo "FAIL float classification"; "$T/ache-floatclass"; exit 1; }
check_diff "$T/ache-floatclass.ache"
emit_diff "$T/ache-floatclass.ache"
reject "is_nan int arg" 'fn main() { print(is_nan(1)) }'
check_diff "$T/ache-reject.ache"
reject "is_inf arity" 'fn main() { print(is_inf(1.0, 2.0)) }'
check_diff "$T/ache-reject.ache"
reject "is_finite redefinition" 'fn is_finite(x: float) -> bool { return true } fn main() { }'
check_diff "$T/ache-reject.ache"
# floor/ceil round without libm: signed zero survives (ceil of a
# negative fraction is -0), values at and past 2^52 are already
# integral and pass through, nan/inf pass through, subnormals round
# to the nearest integer on their side of zero
printf 'fn main() { print(floor(1.5)) print(floor(-1.5)) print(ceil(1.5)) print(ceil(-1.5)) print(floor(-0.5)) print(ceil(-0.5)) print(floor(0.5)) print(ceil(0.5)) print(floor(-0.0)) print(ceil(-0.0)) print(floor(2.0)) print(ceil(-2.0)) print(floor(4503599627370495.5)) print(ceil(-4503599627370495.5)) print(floor(parse_float("1e308"))) print(is_nan(floor(0.0 / 0.0))) print(is_inf(ceil(parse_float("inf")))) print(floor(parse_float("5e-324"))) print(ceil(parse_float("-5e-324"))) }\n' > "$T/ache-floorceil.ache"
"$SEED" emit-c "$T/ache-floorceil.ache" > "$T/ache-floorceil.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-floorceil" "$T/ache-floorceil.c"
[ "$("$T/ache-floorceil")" = "1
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
-0" ] || { echo "FAIL floor/ceil"; "$T/ache-floorceil"; exit 1; }
check_diff "$T/ache-floorceil.ache"
emit_diff "$T/ache-floorceil.ache"
reject "floor int arg" 'fn main() { print(floor(1)) }'
check_diff "$T/ache-reject.ache"
reject "ceil arity" 'fn main() { print(ceil(1.0, 2.0)) }'
check_diff "$T/ache-reject.ache"
reject "floor redefinition" 'fn floor(x: float) -> float { return x } fn main() { }'
check_diff "$T/ache-reject.ache"
# sqrt is correctly rounded without libm (integer root of the
# scaled mantissa): exact on perfect squares, -0 stays -0, a
# negative input is nan, inf and subnormal inputs round right
printf 'fn main() { print(sqrt(2.0)) print(sqrt(4.0)) print(sqrt(0.25)) print(sqrt(0.0)) print(sqrt(-0.0)) print(is_nan(sqrt(-1.0))) print(sqrt(parse_float("inf"))) print(sqrt(1e308)) print(sqrt(parse_float("5e-324"))) print(sqrt(152399025.0)) }\n' > "$T/ache-sqrt.ache"
"$SEED" emit-c "$T/ache-sqrt.ache" > "$T/ache-sqrt.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-sqrt" "$T/ache-sqrt.c"
[ "$("$T/ache-sqrt")" = "1.41421
2
0.5
0
-0
1
inf
1e+154
2.22276e-162
12345" ] || { echo "FAIL sqrt"; "$T/ache-sqrt"; exit 1; }
check_diff "$T/ache-sqrt.ache"
emit_diff "$T/ache-sqrt.ache"
reject "sqrt int arg" 'fn main() { print(sqrt(4)) }'
check_diff "$T/ache-reject.ache"
reject "sqrt redefinition" 'fn sqrt(x: float) -> float { return x } fn main() { }'
check_diff "$T/ache-reject.ache"
# len/byte_at/slice share a one-entry string-length cache:
# alternating strings must never see each other's length, and
# bounds traps stay exact
printf 'fn main() { let a = "hello" let b = "hi" let mut i = 0 let mut sum = 0 while i < 1000 { sum += len(a) + len(b) + byte_at(a, 4) + byte_at(b, 1) i += 1 } print(sum) print(slice(a, 1, 3)) print(slice(b, 0, 2)) print(len("")) print(len(a + b)) }\n' > "$T/ache-strlencache.ache"
"$SEED" emit-c "$T/ache-strlencache.ache" > "$T/ache-strlencache.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-strlencache" "$T/ache-strlencache.c"
[ "$("$T/ache-strlencache")" = "223000
el
hi
0
7" ] || { echo "FAIL string length cache"; "$T/ache-strlencache"; exit 1; }
check_diff "$T/ache-strlencache.ache"
emit_diff "$T/ache-strlencache.ache"
printf 'fn main() { let a = "hello" print(len(a)) print(byte_at(a, 5)) }\n' > "$T/ache-byteoob.ache"
"$SEED" emit-c "$T/ache-byteoob.ache" > "$T/ache-byteoob.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-byteoob" "$T/ache-byteoob.c"
rc=0; "$T/ache-byteoob" > /dev/null 2>&1 || rc=$?
[ $rc -eq 1 ] || { echo "FAIL byte_at bounds after cache rc=$rc"; exit 1; }
# upper/lower fold ASCII only; digits, punctuation and non-ASCII
# bytes pass through, the input string is not mutated
printf 'fn main() { let s = "Hello, World! 123" print(upper(s)) print(lower(s)) print(s) print(upper("")) print(lower("ABC xyz")) print(upper("a-z A-Z")) }\n' > "$T/ache-case.ache"
"$SEED" emit-c "$T/ache-case.ache" > "$T/ache-case.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-case" "$T/ache-case.c"
[ "$("$T/ache-case")" = "HELLO, WORLD! 123
hello, world! 123
Hello, World! 123

abc xyz
A-Z A-Z" ] || { echo "FAIL upper/lower"; exit 1; }
check_diff "$T/ache-case.ache"
emit_diff "$T/ache-case.ache"
reject "upper arity" 'fn main() { print(upper()) }'
check_diff "$T/ache-reject.ache"
reject "lower int arg" 'fn main() { print(lower(1)) }'
check_diff "$T/ache-reject.ache"
reject "upper redefinition" 'fn upper(s: string) -> string { return s } fn main() { }'
check_diff "$T/ache-reject.ache"
reject "lower redefinition" 'fn lower(s: string) -> string { return s } fn main() { }'
check_diff "$T/ache-reject.ache"
# repeat: zero or negative count and an empty string give "",
# an unallocatable result traps instead of wrapping the size
printf 'fn main() { print(repeat("ab", 3)) print(repeat("x", 1)) print(len(repeat("ab", 0))) print(len(repeat("ab", -2))) print(len(repeat("", 5))) print(repeat("-", 5)) }\n' > "$T/ache-repeat.ache"
"$SEED" emit-c "$T/ache-repeat.ache" > "$T/ache-repeat.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-repeat" "$T/ache-repeat.c"
[ "$("$T/ache-repeat")" = "ababab
x
0
0
0
-----" ] || { echo "FAIL repeat"; exit 1; }
check_diff "$T/ache-repeat.ache"
emit_diff "$T/ache-repeat.ache"
printf 'fn main() { print(repeat("ab", 9223372036854775807)) }\n' > "$T/ache-repeat-big.ache"
"$SEED" emit-c "$T/ache-repeat-big.ache" > "$T/ache-repeat-big.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-repeat-big" "$T/ache-repeat-big.c"
rc=0; "$T/ache-repeat-big" > /dev/null 2> "$T/ache-repeat-big.err" || rc=$?
[ $rc -eq 1 ] && grep -q "repeat: result too large" "$T/ache-repeat-big.err" || { echo "FAIL repeat overflow rc=$rc"; exit 1; }
# a count under the size cap but far beyond allocatable memory
# must trap as out of memory (the checked allocator), not write
# through a null malloc result; "result too large" is only the
# size-cap trap above, matching the native backend's two traps
printf 'fn main() { print(repeat("a", 4000000000000000000)) }\n' > "$T/ache-repeat-oom.ache"
"$SEED" emit-c "$T/ache-repeat-oom.ache" > "$T/ache-repeat-oom.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-repeat-oom" "$T/ache-repeat-oom.c"
rc=0; "$T/ache-repeat-oom" > /dev/null 2> "$T/ache-repeat-oom.err" || rc=$?
[ $rc -eq 1 ] && grep -qx "out of memory" "$T/ache-repeat-oom.err" || { echo "FAIL repeat oom rc=$rc"; exit 1; }
reject "repeat arity" 'fn main() { print(repeat("a")) }'
check_diff "$T/ache-reject.ache"
reject "repeat string count" 'fn main() { print(repeat("a", "b")) }'
check_diff "$T/ache-reject.ache"
reject "repeat redefinition" 'fn repeat(s: string, n: int) -> string { return s } fn main() { }'
check_diff "$T/ache-reject.ache"
# trim_chars: byte cutset from both ends; empty cutset is the
# identity, an all-cutset string trims to ""
printf 'fn main() { print(trim_chars("xxhelloxy", "xy")) print(trim_chars("  hi  ", "")) print(len(trim_chars("aaa", "a"))) print(trim_chars("abca", "ac")) print(trim_chars("", "x")) }\n' > "$T/ache-trimchars.ache"
"$SEED" emit-c "$T/ache-trimchars.ache" > "$T/ache-trimchars.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-trimchars" "$T/ache-trimchars.c"
[ "$("$T/ache-trimchars")" = "hello
  hi  
0
b" ] || { echo "FAIL trim_chars"; exit 1; }
check_diff "$T/ache-trimchars.ache"
emit_diff "$T/ache-trimchars.ache"
reject "trim_chars arity" 'fn main() { print(trim_chars("a")) }'
check_diff "$T/ache-reject.ache"
reject "trim_chars int cutset" 'fn main() { print(trim_chars("a", 1)) }'
check_diff "$T/ache-reject.ache"
reject "trim_chars redefinition" 'fn trim_chars(s: string, c: string) -> string { return s } fn main() { }'
check_diff "$T/ache-reject.ache"
# a long cutset must not make trim_chars quadratic: the cutset is
# tabled once, so 100k of string against 100k of cutset is instant
printf 'fn main() { print(len(trim_chars(repeat("a", 100000), repeat("b", 100000) + "a"))) print(len(trim_chars(repeat("ab", 50000), repeat("c", 100000)))) }\n' > "$T/ache-trimchars-big.ache"
"$SEED" emit-c "$T/ache-trimchars-big.ache" > "$T/ache-trimchars-big.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-trimchars-big" "$T/ache-trimchars-big.c"
[ "$($TO "$T/ache-trimchars-big")" = "0
100000" ] || { echo "FAIL trim_chars long cutset"; exit 1; }
emit_diff "$T/ache-trimchars-big.ache"
# alternating len/byte_at/ends_with over two long strings must
# stay linear: the length cache has 64 slots, so neither string
# evicts the other (one entry made this quadratic)
printf 'fn main() { let a = repeat("a", 200000) let b = repeat("b", 200000) let mut sum = 0 let mut i = 0 while i < 200000 { sum += byte_at(a, i) + byte_at(b, i) + len(a) + len(b) if ends_with(a, "a") { sum += 1 } i += 1 } print(sum) }\n' > "$T/ache-lencache.ache"
"$SEED" emit-c "$T/ache-lencache.ache" > "$T/ache-lencache.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-lencache" "$T/ache-lencache.c"
[ "$($TO "$T/ache-lencache")" = "80039200000" ] || { echo "FAIL length cache alternation"; exit 1; }
emit_diff "$T/ache-lencache.ache"
# pad_left/pad_right: byte width, pad string cycles and truncates;
# already-wide and negative widths pass through, an empty pad traps
# only when padding is needed, huge widths trap instead of wrapping
printf 'fn main() { print(pad_left("42", 5, "0")) print(pad_right("ab", 5, "xy")) print(pad_left("hello", 3, "0")) print(pad_right("hi", -1, "x")) print(pad_left("hi", 2, "")) print(pad_left("", 3, "ab")) }\n' > "$T/ache-pad.ache"
"$SEED" emit-c "$T/ache-pad.ache" > "$T/ache-pad.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-pad" "$T/ache-pad.c"
[ "$("$T/ache-pad")" = "00042
abxyx
hello
hi
hi
aba" ] || { echo "FAIL pad"; exit 1; }
check_diff "$T/ache-pad.ache"
emit_diff "$T/ache-pad.ache"
printf 'fn main() { print(pad_left("a", 5, "")) }\n' > "$T/ache-pad-empty.ache"
"$SEED" emit-c "$T/ache-pad-empty.ache" > "$T/ache-pad-empty.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-pad-empty" "$T/ache-pad-empty.c"
rc=0; "$T/ache-pad-empty" > /dev/null 2> "$T/ache-pad-empty.err" || rc=$?
[ $rc -eq 1 ] && grep -q "pad_left: empty pad" "$T/ache-pad-empty.err" || { echo "FAIL pad empty rc=$rc"; exit 1; }
printf 'fn main() { print(pad_right("a", 9223372036854775807, "x")) }\n' > "$T/ache-pad-big.ache"
"$SEED" emit-c "$T/ache-pad-big.ache" > "$T/ache-pad-big.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-pad-big" "$T/ache-pad-big.c"
rc=0; "$T/ache-pad-big" > /dev/null 2> "$T/ache-pad-big.err" || rc=$?
[ $rc -eq 1 ] && grep -q "pad_right: result too large" "$T/ache-pad-big.err" || { echo "FAIL pad big rc=$rc"; exit 1; }
reject "pad_left arity" 'fn main() { print(pad_left("a", 5)) }'
check_diff "$T/ache-reject.ache"
reject "pad_right string width" 'fn main() { print(pad_right("a", "5", "x")) }'
check_diff "$T/ache-reject.ache"
reject "pad_left redefinition" 'fn pad_left(s: string, w: int, p: string) -> string { return s } fn main() { }'
check_diff "$T/ache-reject.ache"
# hex integer literals: 0x/0X, underscores between digits, value
# capped at int64 max like decimal; match patterns key by value,
# so 0x10 duplicates 16 and -0x0 duplicates 0
printf 'fn main() { print(0xFF) print(0X10) print(0xdead_beef) print(0x0) print(-0xA) print(0x7FFFFFFFFFFFFFFF) print(0xCC & 0x0F) let x = 0x2A print(match x { 0x2a => 1, _ => 0 }) }\n' > "$T/ache-hex.ache"
"$SEED" emit-c "$T/ache-hex.ache" > "$T/ache-hex.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-hex" "$T/ache-hex.c"
[ "$("$T/ache-hex")" = "255
16
3735928559
0
-10
9223372036854775807
12
1" ] || { echo "FAIL hex literals"; exit 1; }
"$SEED" lex "$T/ache-hex.ache" > "$T/ache-seed.tokens"
"$T/ache-lex" "$T/ache-hex.ache" > "$T/ache-self.tokens"
diff "$T/ache-seed.tokens" "$T/ache-self.tokens"
"$SEED" parse "$T/ache-hex.ache" > "$T/ache-seed.ast"
"$T/ache-parse" "$T/ache-hex.ache" > "$T/ache-self.ast"
diff "$T/ache-seed.ast" "$T/ache-self.ast"
check_diff "$T/ache-hex.ache"
emit_diff "$T/ache-hex.ache"
printf 'fn main() { print(0x) }\n' > "$T/ache-badhex.ache"
se=0; "$SEED" lex "$T/ache-badhex.ache" > "$T/ache-seed.out" 2> "$T/ache-seed.err" || se=$?
ee=0; "$T/ache-lex" "$T/ache-badhex.ache" > "$T/ache-self.out" 2> "$T/ache-self.err" || ee=$?
[ $se -eq 1 ] && [ $ee -eq 1 ] || { echo "FAIL bad hex exit ($se/$ee)"; exit 1; }
[ ! -s "$T/ache-seed.out" ] && [ ! -s "$T/ache-self.out" ] || { echo "FAIL bad hex stdout not empty"; exit 1; }
diff "$T/ache-seed.err" "$T/ache-self.err"
check_diff "$T/ache-badhex.ache"
emit_diff "$T/ache-badhex.ache"
reject "hex underscore only" 'fn main() { print(0x_) }'
check_diff "$T/ache-reject.ache"
reject "hex out of range" 'fn main() { print(0x8000000000000000) }'
# float literals out of double range are rejected like oversized
# ints: overflow to inf and underflow of a nonzero literal to zero
# would otherwise trip gcc -Woverflow under -Werror or silently
# change the value; rounding to the largest finite double or to a
# subnormal stays legal
{ printf 'fn main() { print('; head -c 400 /dev/zero | tr '\0' 9; printf '.0) }\n'; } > "$T/ache-floatbig.ache"
expect_fail 1 "float overflow accepted" "$SEED" check "$T/ache-floatbig.ache" 2>/dev/null
check_diff "$T/ache-floatbig.ache"
emit_diff "$T/ache-floatbig.ache"
{ printf 'fn main() { print(0.'; head -c 400 /dev/zero | tr '\0' 0; printf '1) }\n'; } > "$T/ache-floattiny.ache"
expect_fail 1 "float underflow accepted" "$SEED" check "$T/ache-floattiny.ache" 2>/dev/null
check_diff "$T/ache-floattiny.ache"
emit_diff "$T/ache-floattiny.ache"
{ printf 'fn main() { print(17976931348623157'; head -c 292 /dev/zero | tr '\0' 0; printf '.0) print(0.'; head -c 323 /dev/zero | tr '\0' 0; printf '5) }\n'; } > "$T/ache-floatbound.ache"
"$SEED" emit-c "$T/ache-floatbound.ache" > "$T/ache-floatbound.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-floatbound" "$T/ache-floatbound.c"
[ "$("$T/ache-floatbound")" = "1.79769e+308
4.94066e-324" ] || { echo "FAIL float boundary literals"; exit 1; }
check_diff "$T/ache-floatbound.ache"
emit_diff "$T/ache-floatbound.ache"
# exponent float literals: 1e3, 1.5e-3, 2E+2; a zero mantissa
# stays zero however large the exponent digits, and range checks
# apply to exponent form exactly as to plain form
printf 'fn main() { print(1e3) print(1.5e-3) print(2E+2) print(0e-999) print(0.0e999) print(str_float(1.7976931348623157e308)) print(str_float(5e-324)) print(1_0e1_0) }\n' > "$T/ache-floatexp.ache"
"$SEED" emit-c "$T/ache-floatexp.ache" > "$T/ache-floatexp.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-floatexp" "$T/ache-floatexp.c"
[ "$("$T/ache-floatexp")" = "1000
0.0015
200
0
0
1.7976931348623157e+308
5e-324
1e+11" ] || { echo "FAIL exponent float literals"; "$T/ache-floatexp"; exit 1; }
check_diff "$T/ache-floatexp.ache"
emit_diff "$T/ache-floatexp.ache"
reject "float bare exponent" 'fn main() { print(1e) }'
check_diff "$T/ache-reject.ache"
reject "float exponent sign only" 'fn main() { print(1.5e+) }'
check_diff "$T/ache-reject.ache"
reject "float exponent overflow" 'fn main() { print(1e999) }'
check_diff "$T/ache-reject.ache"
reject "float exponent underflow" 'fn main() { print(1e-999) }'
check_diff "$T/ache-reject.ache"
# float match arms key by value: exponent and plain spellings of
# one value duplicate, and -0e5 duplicates 0.0
reject "exponent duplicate arm" 'fn main() { print(match 1000.0 { 1e3 => 1, 1000.0 => 2, _ => 3 }) }'
check_diff "$T/ache-reject.ache"
reject "exponent case duplicate arm" 'fn main() { print(match 1000.0 { 1E3 => 1, 1e3 => 2, _ => 3 }) }'
check_diff "$T/ache-reject.ache"
reject "negative zero exponent arm" 'fn main() { print(match 0.0 { -0e5 => 1, 0.0 => 2, _ => 3 }) }'
check_diff "$T/ache-reject.ache"
printf 'fn main() { print(match 1.5e3 { 1e3 => 1, 1.5e3 => 2, _ => 3 }) }\n' > "$T/ache-exparm.ache"
"$SEED" emit-c "$T/ache-exparm.ache" > "$T/ache-exparm.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-exparm" "$T/ache-exparm.c"
[ "$("$T/ache-exparm")" = "2" ] || { echo "FAIL exponent match arm"; exit 1; }
check_diff "$T/ache-exparm.ache"
emit_diff "$T/ache-exparm.ache"
check_diff "$T/ache-reject.ache"
reject "hex duplicate arm" 'fn main() { let x = 16 print(match x { 0x10 => 1, 16 => 2, _ => 3 }) }'
check_diff "$T/ache-reject.ache"
reject "hex negative zero arm" 'fn main() { let x = 0 print(match x { -0x0 => 1, 0 => 2, _ => 3 }) }'
check_diff "$T/ache-reject.ache"
reject "hex trailing ident" 'fn main() { print(0x1g) }'
check_diff "$T/ache-reject.ache"
# stdout write failure must not exit 0 with the output silently
# lost: every command reports it as an IO error (exit 2) with a
# stderr diagnostic. /dev/full is Linux/BSD; skip where absent.
if [ -w /dev/full ]; then
    full_cmd() {
        rc=0; "$SEED" "$@" > /dev/full 2> "$T/ache-full.err" || rc=$?
        [ $rc -eq 2 ] && grep -q "stdout: write failed" "$T/ache-full.err" || { echo "FAIL stdout /dev/full: $* rc=$rc"; exit 1; }
    }
    full_cmd emit-c examples/fib.ache
    full_cmd --help
    full_cmd lex examples/fib.ache
    full_cmd parse examples/fib.ache
    full_cmd check examples/fib.ache
    full_cmd info "$T/ache-fib.acheb"
    full_cmd dump "$T/ache-fib.acheb"
fi
# generated programs follow the same rule on every exit path:
# fallthrough, return print(...), and exit(0) report a stdout or
# stderr write failure as exit 2; an explicit nonzero exit code
# is kept as-is
printf 'fn main() { print("hello") eprint("oops") }\n' > "$T/ache-wfull.ache"
"$SEED" emit-c "$T/ache-wfull.ache" > "$T/ache-wfull.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-wfull" "$T/ache-wfull.c"
emit_diff "$T/ache-wfull.ache"
printf 'fn main() { print("x") return print("y") }\n' > "$T/ache-wfull2.ache"
"$SEED" emit-c "$T/ache-wfull2.ache" > "$T/ache-wfull2.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-wfull2" "$T/ache-wfull2.c"
printf 'fn main() { print("x") exit(0) }\n' > "$T/ache-wfull3.ache"
"$SEED" emit-c "$T/ache-wfull3.ache" > "$T/ache-wfull3.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-wfull3" "$T/ache-wfull3.c"
printf 'fn main() { print("x") exit(3) }\n' > "$T/ache-wfull4.ache"
"$SEED" emit-c "$T/ache-wfull4.ache" > "$T/ache-wfull4.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-wfull4" "$T/ache-wfull4.c"
# a valued return from main, and any exit code the OS reports
# as 0 (256), take the same delivery check as exit(0)
printf 'fn main() -> int { print("x") return 0 }\n' > "$T/ache-wfull5.ache"
"$SEED" emit-c "$T/ache-wfull5.ache" > "$T/ache-wfull5.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-wfull5" "$T/ache-wfull5.c"
emit_diff "$T/ache-wfull5.ache"
printf 'fn main() { print("x") exit(256) }\n' > "$T/ache-wfull6.ache"
"$SEED" emit-c "$T/ache-wfull6.ache" > "$T/ache-wfull6.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-wfull6" "$T/ache-wfull6.c"
emit_diff "$T/ache-wfull6.ache"
printf 'fn main() -> int { print("x") return 256 }\n' > "$T/ache-wfull7.ache"
"$SEED" emit-c "$T/ache-wfull7.ache" > "$T/ache-wfull7.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-wfull7" "$T/ache-wfull7.c"
emit_diff "$T/ache-wfull7.ache"
if [ -w /dev/full ]; then
    rc=0; "$T/ache-wfull" > /dev/full 2> "$T/ache-full.err" || rc=$?
    [ $rc -eq 2 ] && grep -q "stdout: write failed" "$T/ache-full.err" || { echo "FAIL generated stdout /dev/full rc=$rc"; exit 1; }
    rc=0; "$T/ache-wfull" 2> /dev/full > /dev/null || rc=$?
    [ $rc -eq 2 ] || { echo "FAIL generated stderr /dev/full rc=$rc"; exit 1; }
    for prog in "$T/ache-wfull2" "$T/ache-wfull3" "$T/ache-wfull5" "$T/ache-wfull6" "$T/ache-wfull7"; do
        rc=0; "$prog" > /dev/full 2>/dev/null || rc=$?
        [ $rc -eq 2 ] || { echo "FAIL $prog /dev/full rc=$rc"; exit 1; }
    done
    rc=0; "$T/ache-wfull4" > /dev/full 2>/dev/null || rc=$?
    [ $rc -eq 3 ] || { echo "FAIL exit(3) not kept rc=$rc"; exit 1; }
fi
for prog in "$T/ache-wfull" "$T/ache-wfull5" "$T/ache-wfull6" "$T/ache-wfull7"; do
    "$prog" > /dev/null 2>/dev/null || { echo "FAIL $prog normal exit"; exit 1; }
done
# a closed pipe is the same IO error, not a SIGPIPE death (141)
# with no diagnostic: seed CLI (emit-c and lex alike) and the
# generated program all ignore SIGPIPE and report exit 2.
# pipefail (set at the top) makes rc the failing side's status.
rc=0; "$SEED" emit-c compiler/emit.ache 2> "$T/ache-pipe.err" | head -c 10 > /dev/null || rc=$?
[ $rc -eq 2 ] && grep -q "stdout: write failed" "$T/ache-pipe.err" || { echo "FAIL seed closed pipe rc=$rc"; exit 1; }
printf 'fn main() { for i in 0..20000 { print("0123456789") } }\n' > "$T/ache-spam.ache"
"$SEED" emit-c "$T/ache-spam.ache" > "$T/ache-spam.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-spam" "$T/ache-spam.c"
rc=0; "$T/ache-spam" 2> "$T/ache-pipe.err" | head -c 10 > /dev/null || rc=$?
[ $rc -eq 2 ] && grep -q "stdout: write failed" "$T/ache-pipe.err" || { echo "FAIL generated closed pipe rc=$rc"; exit 1; }
{ i=0; while [ $i -lt 5000 ]; do printf 'fn f%d() { print(12345) }\n' $i; i=$((i+1)); done; } > "$T/ache-biglex.ache"
rc=0; "$SEED" lex "$T/ache-biglex.ache" 2> "$T/ache-pipe.err" | head -c 10 > /dev/null || rc=$?
[ $rc -eq 2 ] && grep -q "stdout: write failed" "$T/ache-pipe.err" || { echo "FAIL ache lex closed pipe rc=$rc"; exit 1; }
if [ -w /dev/full ]; then
    rc=0; "$SEED" lex examples/vision/hello.ache > /dev/full 2> "$T/ache-pipe.err" || rc=$?
    [ $rc -eq 2 ] && grep -q "stdout: write failed" "$T/ache-pipe.err" || { echo "FAIL ache lex /dev/full rc=$rc"; exit 1; }
fi
# a file-size limit is the same IO error, not a SIGXFSZ death
# (153) with no diagnostic: all of them ignore SIGXFSZ too.
# ulimit -f units vary (512 or 1024 bytes); either is far below
# the output these produce.
rc=0; ( ulimit -f 1; "$SEED" emit-c compiler/emit.ache > "$T/ache-xfsz.out" 2> "$T/ache-pipe.err" ) || rc=$?
[ $rc -eq 2 ] && grep -q "stdout: write failed" "$T/ache-pipe.err" || { echo "FAIL seed file-size limit rc=$rc"; exit 1; }
rc=0; ( ulimit -f 1; "$T/ache-spam" > "$T/ache-xfsz.out" 2> "$T/ache-pipe.err" ) || rc=$?
[ $rc -eq 2 ] && grep -q "stdout: write failed" "$T/ache-pipe.err" || { echo "FAIL generated file-size limit rc=$rc"; exit 1; }
rc=0; ( ulimit -f 1; "$SEED" lex "$T/ache-biglex.ache" > "$T/ache-xfsz.out" 2> "$T/ache-pipe.err" ) || rc=$?
[ $rc -eq 2 ] && grep -q "stdout: write failed" "$T/ache-pipe.err" || { echo "FAIL ache lex file-size limit rc=$rc"; exit 1; }
# a raw CR byte inside a string is legal and keeps its value;
# codegen escapes it so the C literal stays valid under -Werror
printf 'fn main() { print(len("a\rb")) print("a\rb" == "a\\rb") print(match "x\ry" { "x\\ry" => 7, _ => 0 }) }\n' > "$T/ache-rawcr.ache"
"$SEED" emit-c "$T/ache-rawcr.ache" > "$T/ache-rawcr.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-rawcr" "$T/ache-rawcr.c"
[ "$("$T/ache-rawcr")" = "3
1
7" ] || { echo "FAIL raw CR string"; exit 1; }
check_diff "$T/ache-rawcr.ache"
emit_diff "$T/ache-rawcr.ache"
# a long literal containing one raw CR must not send the
# self-hosted emitter quadratic (chr-by-chr += retained every
# prefix); emit_diff runs it under the timeout and byte-compares
{ printf 'fn main() { print(len("'; head -c 100000 /dev/zero | tr '\0' 'a'; printf '\r")) }\n'; } > "$T/ache-longcr.ache"
"$SEED" emit-c "$T/ache-longcr.ache" > "$T/ache-longcr.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-longcr" "$T/ache-longcr.c"
[ "$("$T/ache-longcr")" = "100001" ] || { echo "FAIL long raw CR literal"; exit 1; }
emit_diff "$T/ache-longcr.ache"
# string match arms duplicate by decoded value: a raw tab and
# the \t escape (likewise raw CR and \r) are the same arm
printf 'fn main() { print(match "a\tb" { "a\\tb" => 1, "a\tb" => 2, _ => 0 }) }\n' > "$T/ache-dupstr.ache"
rc=0; "$SEED" check "$T/ache-dupstr.ache" 2>/dev/null || rc=$?
[ $rc -eq 1 ] || { echo "FAIL duplicate string arm tab rc=$rc"; exit 1; }
check_diff "$T/ache-dupstr.ache"
printf 'fn main() { print(match "a\rb" { "a\\rb" => 1, "a\rb" => 2, _ => 0 }) }\n' > "$T/ache-dupstr2.ache"
rc=0; "$SEED" check "$T/ache-dupstr2.ache" 2>/dev/null || rc=$?
[ $rc -eq 1 ] || { echo "FAIL duplicate string arm CR rc=$rc"; exit 1; }
check_diff "$T/ache-dupstr2.ache"
printf 'fn main() { print(match "a\tb" { "a\\tb" => 1, "a\\rc" => 2, _ => 0 }) }\n' > "$T/ache-nodupstr.ache"
"$SEED" emit-c "$T/ache-nodupstr.ache" > "$T/ache-nodupstr.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-nodupstr" "$T/ache-nodupstr.c"
[ "$("$T/ache-nodupstr")" = "1" ] || { echo "FAIL distinct string arms"; exit 1; }
check_diff "$T/ache-nodupstr.ache"
emit_diff "$T/ache-nodupstr.ache"
# a long string arm containing an escape must not send the
# self-hosted checker quadratic either, and its decoded key must
# still collide with the same arm spelled with a raw tab
{ printf 'fn main() { print(match "x" { "'; head -c 100000 /dev/zero | tr '\0' 'a'; printf '\\t" => 1, "'; head -c 100000 /dev/zero | tr '\0' 'a'; printf '\t" => 2, _ => 0 }) }\n'; } > "$T/ache-longarm.ache"
rc=0; "$SEED" check "$T/ache-longarm.ache" 2>/dev/null || rc=$?
[ $rc -eq 1 ] || { echo "FAIL duplicate long string arm rc=$rc"; exit 1; }
check_diff "$T/ache-longarm.ache"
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
"$SEED" emit-c compiler/elf.ache > "$T/ache-elf.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-elf" "$T/ache-elf.c"
"$T/ache-elf" "$T/ache-hello"
"$T/ache-elf" "$T/ache-hello2"
cmp "$T/ache-hello" "$T/ache-hello2"
# elf rejects extra arguments like every other tool, instead
# of silently ignoring everything past the output path
rm -f "$T/ache-elf-extra-out"
rc=0; "$T/ache-elf" "$T/ache-elf-extra-out" extra > /dev/null 2> "$T/ache-cli.err" || rc=$?
[ $rc -eq 2 ] || { echo "FAIL elf extra argument rc=$rc"; exit 1; }
grep -q "^usage:" "$T/ache-cli.err" || { echo "FAIL elf extra argument message"; exit 1; }
[ ! -e "$T/ache-elf-extra-out" ] || { echo "FAIL elf extra argument wrote output"; exit 1; }
rc=0; "$T/ache-elf" > /dev/null 2> "$T/ache-cli.err" || rc=$?
[ $rc -eq 2 ] || { echo "FAIL elf no argument rc=$rc"; exit 1; }
grep -q "^usage:" "$T/ache-cli.err" || { echo "FAIL elf no argument message"; exit 1; }
# elf --help prints usage instead of writing an executable
# literally named --help into the working directory
(cd "$T" && "$T/ache-elf" --help > "$T/ache-cli.out" 2> "$T/ache-cli.err") || { echo "FAIL elf --help rc"; exit 1; }
grep -q "^usage:" "$T/ache-cli.out" || { echo "FAIL elf --help output"; exit 1; }
[ ! -e "$T/--help" ] || { echo "FAIL elf --help wrote a file"; exit 1; }
# same trap for --version/-V, and the version it prints must match
# the seed CLI's so the two cannot drift apart
for flag in --version -V; do
    (cd "$T" && "$T/ache-elf" $flag > "$T/ache-cli.out" 2> "$T/ache-cli.err") || { echo "FAIL elf $flag rc"; exit 1; }
    [ "$(cat "$T/ache-cli.out")" = "$("$SEED" --version)" ] || { echo "FAIL elf $flag output"; cat "$T/ache-cli.out"; exit 1; }
    [ ! -e "$T/$flag" ] || { echo "FAIL elf $flag wrote a file"; exit 1; }
done
# defining a label twice is a code-generator bug: the build must
# fail and produce no output file, not silently retarget fixups
sed 's/label_define(msg)/label_define(msg)\n    label_define(msg)/' compiler/elf.ache > "$T/ache-elf-dup.ache"
"$SEED" emit-c "$T/ache-elf-dup.ache" > "$T/ache-elf-dup.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-elf-dup" "$T/ache-elf-dup.c"
rm -f "$T/ache-dup-out"
expect_fail 1 "duplicate label accepted" "$T/ache-elf-dup" "$T/ache-dup-out" 2>/dev/null
[ ! -e "$T/ache-dup-out" ] || { echo "FAIL duplicate label wrote output"; exit 1; }
[ "$(wc -c < "$T/ache-hello")" -eq 20488 ] || { echo "FAIL elf size"; exit 1; }
if [ "$(uname -s)" = "Linux" ] && [ "$(uname -m)" = "x86_64" ]; then
    rmdir "$T/ache-native-demo-dir" 2>/dev/null || true
    rm -f "$T/ache-native-demo-file" "$T/ache-native-demo-moved"
    rc=0; out=$(cd "$T" && "$T/ache-hello") || rc=$?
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
    sed 's/emit_mov_imm32(rsi, 7) \/\/ checked divisor/emit_mov_imm32(rsi, 0) \/\/ checked divisor/' compiler/elf.ache > "$T/ache-elf-trap0.ache"
    sed 's/emit_call(mod_fn) \/\/ checked mod edge/emit_call(div_fn) \/\/ checked mod edge/' compiler/elf.ache > "$T/ache-elf-trap1.ache"
    sed 's/emit_mov_imm32(rsi, 63) \/\/ checked shift count/emit_mov_imm32(rsi, 64) \/\/ checked shift count/' compiler/elf.ache > "$T/ache-elf-trap2.ache"
    sed 's/emit_mov_imm32(rdi, 24) \/\/ arena alloc/emit_mov_imm(rdi, -1) \/\/ arena alloc/' compiler/elf.ache > "$T/ache-elf-trap3.ache"
    sed 's/emit_mov_imm32(rsi, 3) \/\/ byte_at last/emit_mov_imm32(rsi, 4) \/\/ byte_at last/' compiler/elf.ache > "$T/ache-elf-trap4.ache"
    sed 's/emit_mov_imm32(rdx, 3) \/\/ slice end/emit_mov_imm32(rdx, 5) \/\/ slice end/' compiler/elf.ache > "$T/ache-elf-trap5.ache"
    sed 's/emit_mov_imm32(rdi, 65) \/\/ chr demo/emit_mov_imm32(rdi, 0) \/\/ chr demo/' compiler/elf.ache > "$T/ache-elf-trap6.ache"
    sed 's/emit_bytes("123456")/emit_bytes("12x456")/' compiler/elf.ache > "$T/ache-elf-trap7.ache"
    sed 's/emit_bytes("-9223372036854775808")/emit_bytes("-9223372036854775809")/' compiler/elf.ache > "$T/ache-elf-trap8.ache"
    sed 's/emit_mov_imm64(rax, 0xFFFFFFFE, 0x7FFFFFFF)/emit_mov_imm64(rax, 5, 0)/' compiler/elf.ache > "$T/ache-elf-trap9.ache"
    sed 's/emit_lea_rip(rdx, str_r) \/\/ pad_left pad/emit_lea_rip(rdx, str_empty) \/\/ pad_left pad/' compiler/elf.ache > "$T/ache-elf-trap10.ache"
    sed 's/emit_mov_imm32(rsi, 7) \/\/ pad_left width/emit_mov_imm(rsi, 4611686018427387904) \/\/ pad_left width/' compiler/elf.ache > "$T/ache-elf-trap11.ache"
    sed 's/emit_mov_imm64(rax, 0xFFFFFFFF, 0xFFFFFFFF) \/\/ replace bound/emit_mov_imm64(rax, 5, 0) \/\/ replace bound/' compiler/elf.ache > "$T/ache-elf-trap12.ache"
    sed 's/emit_mov_imm32(rdi, 3) \/\/ sleep demo/emit_mov_imm(rdi, -1) \/\/ sleep demo/' compiler/elf.ache > "$T/ache-elf-trap13.ache"
    sed 's/emit_mov_imm32(rdx, 1) \/\/ index_of_from start/emit_mov_imm32(rdx, 5) \/\/ index_of_from start/' compiler/elf.ache > "$T/ache-elf-trap14.ache"
    for spec in "trap0 division by zero" "trap1 division overflow" "trap2 shift count out of range" "trap3 out of memory" "trap4 byte index out of bounds" "trap5 slice out of bounds" "trap6 chr out of range" "trap7 parse_int: invalid integer" "trap8 parse_int: integer out of range" "trap9 repeat: result too large" "trap10 pad_left: empty pad" "trap11 pad_left: result too large" "trap12 replace: result too large" "trap13 sleep_ms: negative duration" "trap14 index_of_from out of bounds"; do
        set -- $spec; name=$1; shift; want="$*"
        "$SEED" emit-c "$T/ache-elf-$name.ache" > "$T/ache-elf-$name.c"
        cc -O2 -Wall -Wextra -Werror -o "$T/ache-elf-$name" "$T/ache-elf-$name.c"
        "$T/ache-elf-$name" "$T/ache-elf-$name.bin"
        rc=0; "$T/ache-elf-$name.bin" > /dev/null 2> "$T/ache-elf-$name.err" || rc=$?
        [ $rc -eq 1 ] && [ "$(cat "$T/ache-elf-$name.err")" = "$want" ] || { echo "FAIL elf $name rc=$rc err=$(cat "$T/ache-elf-$name.err")"; exit 1; }
    done
fi
# std/json.ache is pure Ache with no main of its own; use is by
# concatenation, so the drivers below are json.ache plus a main.
# The stdin driver prints stringify(parse(input)), or
# "ERR <byte offset> <message>"; the python3 block diffs it against
# the json module on a corpus of valid, invalid and documented-
# divergence inputs. The API driver pins builder/accessor behavior
# and that earlier roots survive later parses.
cat std/json.ache > "$T/ache-json-driver.ache"
cat >> "$T/ache-json-driver.ache" <<'EOF'

fn main() {
    let src = read_stdin()
    let root = json_parse(src)
    if root == -1 {
        print("ERR " + str(json_error_offset()) + " " + json_error_message())
    } else {
        print(json_stringify(root))
    }
}
EOF
check_diff "$T/ache-json-driver.ache"
emit_diff "$T/ache-json-driver.ache"
"$SEED" emit-c "$T/ache-json-driver.ache" > "$T/ache-json-driver.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-json-driver" "$T/ache-json-driver.c"
cat std/json.ache > "$T/ache-json-api.ache"
cat >> "$T/ache-json-api.ache" <<'EOF'

fn main() {
    let obj = json_new_object()
    json_set(obj, "name", json_new_string("ache"))
    json_set(obj, "n", json_new_int(42))
    let arr = json_new_array()
    json_push(arr, json_new_bool(true))
    json_push(arr, json_new_null())
    json_push(arr, json_new_float(2.5))
    json_set(obj, "items", arr)
    json_set(obj, "n", json_new_int(43))
    print(json_stringify(obj))
    print(json_len(obj))
    print(json_string(json_get(obj, "name")))
    print(json_int(json_get(obj, "n")))
    print(json_get(obj, "missing"))
    print(json_kind(json_child(arr, 2)))
    print(json_float(json_child(arr, 2)))
    print(json_key(json_child(obj, 0)))
    print(json_is_array(arr))
    print(json_stringify(json_new_float(0.0 / 0.0)))
    let root = json_parse("{\"x\":[10,20]}")
    print(json_int(json_child(json_get(root, "x"), 1)))
    print(json_stringify(obj))
    json_reset()
    let fresh = json_parse("[1]")
    print(json_stringify(fresh))
    print(json_parse("nope"))
    print(json_error_offset())
    print(json_error_message())
}
EOF
"$SEED" emit-c "$T/ache-json-api.ache" > "$T/ache-json-api.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-json-api" "$T/ache-json-api.c"
"$T/ache-json-api" > "$T/ache-json-api.out"
cat > "$T/ache-json-api.expected" <<'EOF'
{"name":"ache","n":43,"items":[true,null,2.5]}
3
ache
43
-1
3
2.5
name
1
null
20
{"name":"ache","n":43,"items":[true,null,2.5]}
[1]
-1
1
invalid literal
EOF
diff "$T/ache-json-api.expected" "$T/ache-json-api.out" || { echo "FAIL json api"; exit 1; }
command -v python3 > /dev/null 2>&1 || { echo "FAIL json differential needs python3"; exit 1; }
python3 - "$T/ache-json-driver" <<'PYEOF' || { echo "FAIL json differential"; exit 1; }
import json, math, subprocess, sys

DRIVER = sys.argv[1]

# Valid inputs: Ache parse+stringify must be semantically equal to
# Python json.loads (exact float equality, -0.0 sign included).
VALID = [
    "null", "true", "false", "0", "-0", "1", "-1", "123456789",
    "9223372036854775807", "-9223372036854775808",
    "0.0", "-0.0", "1.5", "-2.25", "0.1", "3.141592653589793",
    "1e2", "1E2", "1e+2", "1e-2", "1.5e300", "5e-324",
    "2.2250738585072014e-308", "1.7976931348623157e308",
    "123456789.123456789", "1e15", "1e16", "1e20", "1e21", "1e-4",
    "1e-5", "1e-7", "0.30000000000000004",
    '""', '"hello"', '"a\\nb\\tc\\rd\\be\\ff"', '"\\"\\\\\\/"',
    '"\\u0041\\u00e9\\u4e2d\\u6587"', '"\\ud83d\\ude00"',
    '"é中文😀"', '"\\u001f\\u007f"',
    "[]", "{}", "[1,2,3]", '{"a":1,"b":[true,null]}',
    "[[[[[[[[[[1]]]]]]]]]]",
    '{"nested":{"deep":{"list":[1,[2,[3,[4]]]]}}}',
    '  [ 1 ,\t2\r\n]  ', '\n\t {"k" : "v"} \r\n',
    '{"dup":1,"dup":2}', '{"a":1,"b":2,"a":3}',
    '["",0,false,null,[],{}]',
    '{"":"empty key"," ":"space key"}',
    "[" + ",".join(str(i) for i in range(200)) + "]",
    "{" + ",".join('"k%d":%d' % (i, i) for i in range(100)) + "}",
    "[" * 100 + "1" + "]" * 100,
    '"' + "x" * 5000 + '"',
    '"\\ud83d\\ude00\\ud83c\\udf89"',
]

# Valid for Python, rejected by Ache by documented design:
# (input, expected byte offset)
PY_ACCEPTS_ACHE_REJECTS = [
    ("NaN", 0), ("Infinity", 0), ("-Infinity", 1),
    ('"\\ud800"', 1), ('"\\udc00"', 1), ('"\\u0000"', 1),
    ('"\\ud83dX"', 1), ('"\\ud83d\\u0041"', 1),
    ("1e400", 0), ("-1e400", 0),
    ("[" * 600 + "1" + "]" * 600, 512),
]

# Integer beyond int64: Ache parses as float (documented lossy).
BIGINT = ["9223372036854775808", "-9223372036854775809",
          "123456789012345678901234567890"]

# Invalid inputs: (input, expected Ache byte offset).
INVALID = [
    ("", 0), ("   ", 3), ("{} x", 3), ("[1,]", 3),
    ('{"a":1,}', 7), ("{'a':1}", 1), ('{"a" 1}', 5),
    ("[1 2]", 3), ("[1,2", 4), ('{"a":}', 5), ('"abc', 4),
    ('"\\x"', 2), ('"\\u12G4"', 5), ('"a\x01b"', 2),
    ("01", 1), ("+1", 0), ("1.", 2), ("[1e+]", 4),
    ("-", 1), ("tru", 3), ("nulL", 3), ("truex", 4),
    (".5", 0), ("[1,,2]", 3), ('{"a":1 "b":2}', 7),
    ('{"a"}', 4), ("[}", 1), ("{]", 1), ("nul", 3),
    ("fals", 4), ("1e", 2), ("1e+", 3), ("--1", 1),
    ('"\\u12"', 6),
    ('["é",]', 6), ("﻿{}", 0), ("-01", 2), ("0x10", 1),
    ("1_000", 1), ('"a\tb"', 2), ('"a\nb"', 2),
    ("\x0b[]", 0), ("\x0c[]", 0), ("[,1]", 1), ("{a:1}", 1),
]

def run_driver(text):
    p = subprocess.run([DRIVER], input=text.encode("utf-8"),
                       capture_output=True, timeout=30)
    assert p.returncode == 0, (text, p.returncode, p.stderr)
    return p.stdout.decode("utf-8").rstrip("\n")

def same(a, b):
    if isinstance(a, float) and isinstance(b, float):
        return a == b and math.copysign(1, a) == math.copysign(1, b)
    if isinstance(a, list) and isinstance(b, list):
        return len(a) == len(b) and all(same(x, y) for x, y in zip(a, b))
    if isinstance(a, dict) and isinstance(b, dict):
        return a.keys() == b.keys() and all(same(a[k], b[k]) for k in a)
    return type(a) is type(b) and a == b

fails = 0
for text in VALID:
    out = run_driver(text)
    if out.startswith("ERR"):
        print("FAIL valid rejected:", repr(text), out); fails += 1; continue
    want = json.loads(text)
    got = json.loads(out)
    if not same(want, got):
        print("FAIL semantic:", repr(text), "->", out); fails += 1
    # Idempotence: stringify(parse(stringify(parse(x)))) is stable.
    out2 = run_driver(out)
    if out2 != out:
        print("FAIL not idempotent:", repr(text), out, out2); fails += 1

for text, offset in PY_ACCEPTS_ACHE_REJECTS:
    out = run_driver(text)
    if not out.startswith("ERR %d " % offset):
        print("FAIL whitelist reject:", repr(text), out,
              "want offset", offset); fails += 1

for text in BIGINT:
    out = run_driver(text)
    got = json.loads(out)
    if not isinstance(got, float) or got != float(text):
        print("FAIL bigint float fallback:", text, out); fails += 1

for text, offset in INVALID:
    # Python must reject too (except BOM str case, which it does).
    try:
        json.loads(text)
        print("FAIL corpus bug, Python accepts:", repr(text)); fails += 1
    except Exception:
        pass
    out = run_driver(text)
    if not out.startswith("ERR %d " % offset):
        print("FAIL invalid:", repr(text), out, "want offset", offset)
        fails += 1

total = len(VALID) + len(PY_ACCEPTS_ACHE_REJECTS) + len(BIGINT) + len(INVALID)
print("json differential: %d cases, %d failures" % (total, fails))
sys.exit(1 if fails else 0)
PYEOF
# std/csv.ache is pure Ache with no main of its own; use is by
# concatenation, so the drivers below are csv.ache plus a main.
# The stdin driver prints stringify(parse(input)), or
# "ERR <byte offset> <message>"; the python3 block diffs it against
# the csv module on a corpus of valid, invalid and documented-
# divergence inputs. The API driver pins builder/accessor behavior,
# that earlier documents survive later parses, and that only the
# most recent document can still grow.
cat std/csv.ache > "$T/ache-csv-driver.ache"
cat >> "$T/ache-csv-driver.ache" <<'EOF'

fn main() {
    let src = read_stdin()
    let doc = csv_parse(src)
    if doc == -1 {
        print("ERR " + str(csv_error_offset()) + " " + csv_error_message())
    } else {
        print(csv_stringify(doc))
    }
}
EOF
check_diff "$T/ache-csv-driver.ache"
emit_diff "$T/ache-csv-driver.ache"
"$SEED" emit-c "$T/ache-csv-driver.ache" > "$T/ache-csv-driver.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-csv-driver" "$T/ache-csv-driver.c"
cat std/csv.ache > "$T/ache-csv-api.ache"
cat >> "$T/ache-csv-api.ache" <<'EOF'

fn main() {
    let doc = csv_new()
    csv_begin_row(doc)
    csv_push_field("name")
    csv_push_field("note")
    csv_end_row()
    csv_begin_row(doc)
    csv_push_field("ache")
    csv_push_field("a,b")
    csv_end_row()
    csv_begin_row(doc)
    csv_end_row()
    csv_begin_row(doc)
    csv_push_field("")
    csv_end_row()
    print(csv_rows(doc))
    print(csv_cols(doc, 2))
    print(csv_field(doc, 1, 1))
    print(csv_cols(doc, 9))
    print(csv_stringify(doc))
    let doc2 = csv_parse("x,\"y\nz\"\r\n1,2")
    print(csv_rows(doc2))
    print(csv_field(doc2, 0, 1))
    print(csv_field(doc, 0, 0))
    print(csv_begin_row(doc))
    print(csv_push_field("orphan"))
    csv_reset()
    let fresh = csv_parse("a,b\n")
    print(csv_stringify(fresh))
    print(csv_parse("\"unterminated"))
    print(csv_error_offset())
    print(csv_error_message())
}
EOF
"$SEED" emit-c "$T/ache-csv-api.ache" > "$T/ache-csv-api.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-csv-api" "$T/ache-csv-api.c"
"$T/ache-csv-api" > "$T/ache-csv-api.out"
printf '4\n0\na,b\n-1\nname,note\r\nache,"a,b"\r\n\r\n""\r\n\n2\ny\nz\nname\n0\n0\na,b\r\n\n-1\n13\nunterminated quoted field\n' > "$T/ache-csv-api.expected"
diff "$T/ache-csv-api.expected" "$T/ache-csv-api.out" || { echo "FAIL csv api"; exit 1; }
command -v python3 > /dev/null 2>&1 || { echo "FAIL csv differential needs python3"; exit 1; }
python3 - "$T/ache-csv-driver" <<'PYEOF' || { echo "FAIL csv differential"; exit 1; }
import csv, io, subprocess, sys

DRIVER = sys.argv[1]

# Valid inputs: Ache parse+stringify must match Python csv.reader
# semantically and csv.writer (QUOTE_MINIMAL, CRLF) byte for byte.
VALID = [
    "", "a", "a,b,c", "a,b\nc,d\n", "a,b\r\nc,d\r\n", "a\rb\rc",
    "\n", "\r\n", "\r", "\n\n", "\na\n", "a\n\nb\n", "a\n\n",
    ",", ",,", "a,", ",a", "a,,c", ",\n,,\n\n,",
    '""', '""""', '""\n', "\n\"\"\n", '"",""',
    '"a","b"', '"a,b",c', '"a""b",c', '"a\nb",c', '"a\r\nb"',
    '"a\rb"', '" a ","  "', 'a,"",c', '"1","2","3"',
    '"x\ny","q""z",\n\n""\nlast,',
    " a , b ", "\ta\t,b", " ", "  \n ", "a;b|c", "a\\b,c\\,d",
    "001,002", "é,中文,😀", '"é","ß"',
    "x" * 5000, ",".join(str(i) for i in range(200)),
    "\n".join("r%d,v%d" % (i, i) for i in range(100)),
    '"' + '""'.join(["q"] * 200) + '"',
    "a,b\r\n\"x\ny\",\"q\"\"z\",\n\n\"\"\nlast,",
]

# Python's reader accepts these (even strict=True for the bare
# quotes); Ache rejects by documented design: (input, byte offset).
PY_ACCEPTS_ACHE_REJECTS = [
    ('a"b,c', 1), ('a"b"c,d', 1), (' "a",b', 1), ('\t"a",b', 1),
    ('a""b,c', 1), ('a\\"b,c', 2),
    ('"a"x,b', 3), ('"a" ,b', 3), ('"a"\t,b', 3), ('""a', 2),
    ('"a" "b"', 3), ('"a""b"x', 6),
]

# Invalid inputs: (input, expected Ache byte offset). Python
# strict=True rejects these too.
INVALID = [
    ('"a', 2), ('a,"b\nc', 6), ('"a""', 4), ('"""', 3),
    ('"', 1), ('",', 2), ('"""""', 5), ('ok,row\n"bad', 11), ('"a\r\nb', 5),
]

def run_driver(text):
    p = subprocess.run([DRIVER], input=text.encode("utf-8"),
                       capture_output=True, timeout=30)
    assert p.returncode == 0, (text, p.returncode, p.stderr)
    out = p.stdout.decode("utf-8")
    # print() adds exactly one trailing newline after stringify.
    assert out.endswith("\n"), (text, out)
    return out[:-1]

fails = 0
for text in VALID:
    out = run_driver(text)
    if out.startswith("ERR"):
        print("FAIL valid rejected:", repr(text), out); fails += 1
        continue
    want = list(csv.reader(io.StringIO(text, newline="")))
    got = list(csv.reader(io.StringIO(out, newline="")))
    if want != got:
        print("FAIL semantic:", repr(text), want, got); fails += 1
    buf = io.StringIO(newline="")
    csv.writer(buf).writerows(want)
    if buf.getvalue() != out:
        print("FAIL writer bytes:", repr(text),
              repr(buf.getvalue()), repr(out)); fails += 1
    # Idempotence: stringify(parse(stringify(parse(x)))) is stable.
    if run_driver(out) != out:
        print("FAIL not idempotent:", repr(text), repr(out))
        fails += 1

for text, offset in PY_ACCEPTS_ACHE_REJECTS:
    out = run_driver(text)
    if not out.startswith("ERR %d " % offset):
        print("FAIL whitelist reject:", repr(text), out,
              "want offset", offset); fails += 1

for text, offset in INVALID:
    try:
        list(csv.reader(io.StringIO(text, newline=""), strict=True))
        print("FAIL corpus bug, Python strict accepts:", repr(text))
        fails += 1
    except Exception:
        pass
    out = run_driver(text)
    if not out.startswith("ERR %d " % offset):
        print("FAIL invalid:", repr(text), out, "want offset", offset)
        fails += 1

total = len(VALID) + len(PY_ACCEPTS_ACHE_REJECTS) + len(INVALID)
print("csv differential: %d cases, %d failures" % (total, fails))
sys.exit(1 if fails else 0)
PYEOF
# std/builder.ache is pure Ache with no main of its own; use is by
# concatenation, so the drivers below are builder.ache plus a main.
# The API driver pins handle/sentinel/clear/reset behavior and that
# builders interleave; the differential driver diffs builder output
# against naive s += concatenation on a deterministic pseudo-random
# append sequence; the perf driver pins the point of the module:
# building megabytes from small pieces stays linear, where the
# naive loop is quadratic in time and leaked memory. Unlike the
# json/csv drivers, the builder driver also native-compiles on
# this base (only len/push/str/chr/join with an empty separator),
# verified by hand against the native subset compiler; the suite
# gate for that stays tests/native.sh's fixed point, not here.
cat std/builder.ache > "$T/ache-builder-api.ache"
cat >> "$T/ache-builder-api.ache" <<'EOF'

fn main() {
    let a = builder_new()
    let b = builder_new()
    builder_append(a, "hello")
    builder_append(b, "X")
    builder_append(a, " ")
    builder_append_int(a, 42)
    builder_append_char(a, 33)
    builder_append_char(b, 89)
    builder_append_char(b, 90)
    print(builder_build(a))
    print(builder_len(a))
    print(builder_build(b))
    builder_append(a, " again")
    print(builder_build(a))
    print(builder_build(a))
    let mut i = 0
    while i < 200 {
        builder_append_char(b, 97)
        i += 1
    }
    print(builder_len(b))
    print(len(builder_build(b)))
    builder_clear(a)
    print(builder_len(a))
    print("[" + builder_build(a) + "]")
    print(builder_append(0, "no"))
    print(builder_append_char(b, 0))
    print(builder_append_char(b, 256))
    print(builder_len(b))
    print(builder_len(99))
    print(builder_reserve(b, 1000000))
    print(builder_reserve(b, -1))
    print(len(builder_build(b)))
    builder_reset()
    let c = builder_new()
    builder_append(c, "fresh")
    print(builder_build(c))
    print(builder_len(0))
}
EOF
check_diff "$T/ache-builder-api.ache"
emit_diff "$T/ache-builder-api.ache"
"$SEED" emit-c "$T/ache-builder-api.ache" > "$T/ache-builder-api.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-builder-api" "$T/ache-builder-api.c"
"$T/ache-builder-api" > "$T/ache-builder-api.out"
cat > "$T/ache-builder-api.expected" <<'EOF'
hello 42!
9
XYZ
hello 42! again
hello 42! again
203
203
0
[]
0
0
0
203
-1
1
0
203
fresh
-1
EOF
diff "$T/ache-builder-api.expected" "$T/ache-builder-api.out" || { echo "FAIL builder api"; exit 1; }
cat std/builder.ache > "$T/ache-builder-diff.ache"
cat >> "$T/ache-builder-diff.ache" <<'EOF'

fn main() {
    let chunks = ["", "a", "hello ", "0123456789", "é", "xyz", " ", "longer chunk of text", "\t", "42"]
    let a = builder_new()
    let b = builder_new()
    let mut naive_a = ""
    let mut naive_b = ""
    let mut state = 123456789
    let mut i = 0
    while i < 3000 {
        state = (state * 1103515245 + 12345) % 2147483648
        let pick = state % 10
        state = (state * 1103515245 + 12345) % 2147483648
        let mode = state % 4
        if i % 2 == 0 {
            if mode == 0 {
                builder_append_int(a, i - 1500)
                naive_a += str(i - 1500)
            } else if mode == 1 {
                builder_append_char(a, 33 + pick)
                naive_a += chr(33 + pick)
            } else {
                builder_append(a, chunks[pick])
                naive_a += chunks[pick]
            }
        } else {
            if mode == 0 {
                builder_append_int(b, 0 - i)
                naive_b += str(0 - i)
            } else if mode == 1 {
                builder_append_char(b, 97 + pick)
                naive_b += chr(97 + pick)
            } else {
                builder_append(b, chunks[pick])
                naive_b += chunks[pick]
            }
        }
        i += 1
    }
    print(builder_build(a) == naive_a)
    print(builder_build(b) == naive_b)
    print(builder_len(a) == len(naive_a))
    print(builder_len(b) == len(naive_b))
    builder_append(a, "tail")
    naive_a += "tail"
    print(builder_build(a) == naive_a)
    print(builder_build(a) == builder_build(a))
    builder_clear(b)
    print(builder_len(b))
    print(builder_build(b) == "")
    print("builder differential ok")
}
EOF
check_diff "$T/ache-builder-diff.ache"
emit_diff "$T/ache-builder-diff.ache"
"$SEED" emit-c "$T/ache-builder-diff.ache" > "$T/ache-builder-diff.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-builder-diff" "$T/ache-builder-diff.c"
"$T/ache-builder-diff" > "$T/ache-builder-diff.out"
printf '1\n1\n1\n1\n1\n1\n0\n1\nbuilder differential ok\n' > "$T/ache-builder-diff.expected"
diff "$T/ache-builder-diff.expected" "$T/ache-builder-diff.out" || { echo "FAIL builder differential"; exit 1; }
cat std/builder.ache > "$T/ache-builder-perf.ache"
cat >> "$T/ache-builder-perf.ache" <<'EOF'

fn main() {
    let b = builder_new()
    let mut i = 0
    while i < 400000 {
        builder_append(b, "0123456789")
        i += 1
    }
    print(len(builder_build(b)))
    let c = builder_new()
    let mut j = 0
    while j < 200000 {
        builder_append_char(c, 97)
        j += 1
    }
    print(len(builder_build(c)))
}
EOF
"$SEED" emit-c "$T/ache-builder-perf.ache" > "$T/ache-builder-perf.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-builder-perf" "$T/ache-builder-perf.c"
command -v python3 > /dev/null 2>&1 || { echo "FAIL builder perf budget needs python3"; exit 1; }
python3 - "$T/ache-builder-perf" <<'PYEOF' || { echo "FAIL builder perf budget"; exit 1; }
import os, sys

# CPU time (rusage), not wall clock, so a loaded machine cannot
# flake this. Measured on the development machine: 4 MB from
# 400k appends plus 200k char appends is well under 0.1 s CPU;
# the same shape with s += is quadratic and leaks every
# intermediate (100 KB built that way already took ~0.4 s CPU
# and ~480 MB RSS), so a 2 s budget separates linear from
# quadratic with a wide margin on either side.
r, w = os.pipe()
pid = os.fork()
if pid == 0:
    os.dup2(w, 1)
    os.close(r)
    os.close(w)
    os.execv(sys.argv[1], [sys.argv[1]])
os.close(w)
out = b""
while True:
    chunk = os.read(r, 4096)
    if not chunk:
        break
    out += chunk
os.close(r)
_, status, ru = os.wait4(pid, 0)
cpu = ru.ru_utime + ru.ru_stime
if status != 0 or out != b"4000000\n200000\n":
    print("FAIL builder perf output", status, out)
    sys.exit(1)
print("builder perf: %.3f s CPU (budget 2 s)" % cpu)
sys.exit(0 if cpu < 2.0 else 1)
PYEOF
# std/test.ache is pure Ache with no main of its own; use is by
# concatenation, so the drivers below are test.ache plus a main.
# The passing driver covers every assertion kind and pins the
# all-green summary with exit 0; the failing driver pins that a
# failed assertion is reported with its test name and
# expected/got values, later assertions still run, the summary
# counts tests and assertions separately, and the process exits
# exactly 1 -- a trap or crash would not satisfy either. The
# example suite in examples/testing.ache is run the same way.
cat std/test.ache > "$T/ache-test-pass.ache"
cat >> "$T/ache-test-pass.ache" <<'EOF'

fn main() -> int {
    test_begin("arithmetic")
    assert_eq_int(4, 2 + 2)
    assert_true(3 > 2)
    assert_false(3 < 2)
    assert_eq_bool(true, 1 == 1)
    test_end()
    test_begin("strings")
    assert_eq_str("ache", "ach" + "e")
    test_end()
    test_begin("floats")
    assert_eq_float(2.5, 5.0 / 2.0)
    assert_near_float(0.3, 0.1 + 0.2, 0.000001)
    assert_near_float(1.0 / 0.0, 1.0 / 0.0, 0.0)
    assert_is_nan(0.0 / 0.0)
    assert_is_inf(1.0 / 0.0)
    test_end()
    print(test_tests())
    print(test_failed_tests())
    print(test_assertions())
    print(test_failed_assertions())
    return test_summary()
}
EOF
check_diff "$T/ache-test-pass.ache"
emit_diff "$T/ache-test-pass.ache"
"$SEED" emit-c "$T/ache-test-pass.ache" > "$T/ache-test-pass.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-test-pass" "$T/ache-test-pass.c"
rc=0; $TO "$T/ache-test-pass" > "$T/ache-test-pass.out" 2> "$T/ache-test-pass.err" || rc=$?
[ $rc -eq 0 ] || { echo "FAIL test pass rc=$rc"; cat "$T/ache-test-pass.err"; exit 1; }
cat > "$T/ache-test-pass.expected" <<'EOF'
3
0
10
0
test summary: 3 tests (3 passed, 0 failed), 10 assertions (10 passed, 0 failed)
EOF
diff "$T/ache-test-pass.expected" "$T/ache-test-pass.out" || { echo "FAIL test pass output"; exit 1; }
cat std/test.ache > "$T/ache-test-fail.ache"
cat >> "$T/ache-test-fail.ache" <<'EOF'

fn main() -> int {
    assert_true(true)
    test_begin("broken")
    assert_eq_int(5, 2 + 2)
    assert_eq_str("a\nb", "a\"b")
    assert_eq_bool(true, false)
    assert_near_float(1.0, 1.5, 0.1)
    assert_near_float(1.0, 1.0, -0.5)
    assert_near_float(1.0, 1000000.0, 1.0 / 0.0)
    assert_eq_float(0.0 / 0.0, 0.0 / 0.0)
    test_end()
    test_end()
    test_begin("empty")
    test_end()
    test_begin("after")
    assert_true(true)
    return test_summary()
}
EOF
check_diff "$T/ache-test-fail.ache"
emit_diff "$T/ache-test-fail.ache"
"$SEED" emit-c "$T/ache-test-fail.ache" > "$T/ache-test-fail.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-test-fail" "$T/ache-test-fail.c"
expect_fail 1 "test failing suite" "$T/ache-test-fail" > "$T/ache-test-fail.out" 2> "$T/ache-test-fail.err"
cat > "$T/ache-test-fail.expected" <<'EOF'
FAIL [broken] assert_eq_int: expected 5, got 4
FAIL [broken] assert_eq_str: expected "a\nb", got "a\"b"
FAIL [broken] assert_eq_bool: expected true, got false
FAIL [broken] assert_near_float: expected 1.0 +/- 0.1, got 1.5
FAIL [broken] assert_near_float: epsilon must be finite and non-negative, got -0.5
FAIL [broken] assert_near_float: epsilon must be finite and non-negative, got inf
FAIL [broken] assert_eq_float: expected nan, got nan
FAIL [<unnamed>] test_end: no test is open
FAIL [empty] empty test: no assertions ran
test summary: 3 tests (1 passed, 2 failed), 10 assertions (2 passed, 8 failed)
EOF
diff "$T/ache-test-fail.expected" "$T/ache-test-fail.out" || { echo "FAIL test fail output"; exit 1; }
[ ! -s "$T/ache-test-fail.err" ] || { echo "FAIL test fail stderr not empty"; cat "$T/ache-test-fail.err"; exit 1; }
cat std/test.ache examples/testing.ache > "$T/ache-ex-testing.ache"
check_diff "$T/ache-ex-testing.ache"
emit_diff "$T/ache-ex-testing.ache"
"$SEED" emit-c "$T/ache-ex-testing.ache" > "$T/ache-ex-testing.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-ex-testing" "$T/ache-ex-testing.c"
rc=0; $TO "$T/ache-ex-testing" > "$T/ache-ex-testing.out" 2> "$T/ache-ex-testing.err" || rc=$?
[ $rc -eq 0 ] || { echo "FAIL testing example rc=$rc"; cat "$T/ache-ex-testing.err"; exit 1; }
printf 'test summary: 3 tests (3 passed, 0 failed), 8 assertions (8 passed, 0 failed)\n' > "$T/ache-ex-testing.expected"
diff "$T/ache-ex-testing.expected" "$T/ache-ex-testing.out" || { echo "FAIL testing example output"; exit 1; }
# std/args.ache and std/text.ache are pure Ache with no main of
# their own; use is by concatenation, so the drivers below are the
# library plus a main. The args driver registers a fixed spec and
# prints a canonical result; the python block diffs it against
# hand-pinned expectations for the documented grammar, including
# the deliberate divergences from argparse (no abbreviation,
# intermixed positionals, strict int grammar, help precedence).
# The text driver dispatches on argv and transforms stdin; the
# python block diffs it against str.center, str.title, textwrap
# and a dict.fromkeys dedupe where the semantics agree, and pins
# the byte-width divergences explicitly where they do not.
cat std/args.ache > "$T/ache-args-driver.ache"
cat >> "$T/ache-args-driver.ache" <<'EOF'

fn main() -> int {
    args_prog("demo", "demo program")
    args_set_version("demo 1.0")
    args_counter("verbose", "v", "more output")
    args_flag("quiet", "q", "less output")
    args_string("output", "o", "", "write to FILE")
    args_int("count", "n", 1, "repeat count")
    args_float("ratio", "", 0.5, "scale ratio")
    args_list("tag", "", "add a tag")
    args_rest("files", "input files")
    let rc = args_parse()
    if rc == 1 { print("HELP"); return 0 }
    if rc == 3 { print("VERSION"); return 0 }
    if rc != 0 {
        print("ERR " + str(args_error_kind()) + " " + args_error())
        return 2
    }
    print("verbose=" + str(args_get_count("verbose")))
    if args_get_flag("quiet") {
        print("quiet=1")
    } else {
        print("quiet=0")
    }
    if args_present("output") {
        print("output=[" + args_get_string("output") + "]")
    } else {
        print("output=-")
    }
    print("count=" + str(args_get_int("count")))
    print("ratio=" + str_float(args_get_float("ratio")))
    let mut i = 0
    while i < args_list_count("tag") {
        print("tag=[" + args_list_get("tag", i) + "]")
        i += 1
    }
    i = 0
    while i < args_rest_count() {
        print("file=[" + args_rest_get(i) + "]")
        i += 1
    }
    return 0
}
EOF
check_diff "$T/ache-args-driver.ache"
emit_diff "$T/ache-args-driver.ache"
"$SEED" emit-c "$T/ache-args-driver.ache" > "$T/ache-args-driver.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-args-driver" "$T/ache-args-driver.c"
command -v python3 > /dev/null 2>&1 || { echo "FAIL args differential needs python3"; exit 1; }
python3 - "$T/ache-args-driver" <<'PYEOF' || { echo "FAIL args differential"; exit 1; }
import subprocess, sys
DRIVER = sys.argv[1]
def ok(verbose=0, quiet=0, output="-", count=1, ratio="0.5", tags=(), files=()):
    lines = ["verbose=%d" % verbose, "quiet=%d" % quiet,
             "output=%s" % output, "count=%d" % count, "ratio=%s" % ratio]
    lines += ["tag=[%s]" % t for t in tags]
    lines += ["file=[%s]" % f for f in files]
    return "\n".join(lines) + "\n"
CASES = [
    ([], ok(), 0),
    (["f"], ok(files=["f"]), 0),
    (["a", "b"], ok(files=["a", "b"]), 0),
    (["-"], ok(files=["-"]), 0),
    (["--"], ok(), 0),
    (["--", "-v"], ok(files=["-v"]), 0),
    (["--", "--help"], ok(files=["--help"]), 0),
    (["--", "--"], ok(files=["--"]), 0),
    (["f", "--", "-o"], ok(files=["f", "-o"]), 0),
    (["-v"], ok(verbose=1), 0),
    (["-vv"], ok(verbose=2), 0),
    (["-vq"], ok(verbose=1, quiet=1), 0),
    (["-qv"], ok(verbose=1, quiet=1), 0),
    (["-vqv"], ok(verbose=2, quiet=1), 0),
    (["-q", "-q"], ok(quiet=1), 0),
    (["-o", "out"], ok(output="[out]"), 0),
    (["-oout"], ok(output="[out]"), 0),
    (["-o=out"], ok(output="[out]"), 0),
    (["-vo", "out"], ok(verbose=1, output="[out]"), 0),
    (["-voout"], ok(verbose=1, output="[out]"), 0),
    (["-ov"], ok(output="[v]"), 0),
    (["-o", "-"], ok(output="[-]"), 0),
    (["-n", "42"], ok(count=42), 0),
    (["-n42"], ok(count=42), 0),
    (["-n-5"], ok(count=-5), 0),
    (["-vn", "7"], ok(verbose=1, count=7), 0),
    (["-o", "a=b"], ok(output="[a=b]"), 0),
    (["-o", ""], ok(output="[]"), 0),
    (["--verbose", "--verbose"], ok(verbose=2), 0),
    (["--quiet"], ok(quiet=1), 0),
    (["--output", "out"], ok(output="[out]"), 0),
    (["--output=out"], ok(output="[out]"), 0),
    (["--output="], ok(output="[]"), 0),
    (["--output=-v"], ok(output="[-v]"), 0),
    (["--count=-5"], ok(count=-5), 0),
    (["--count", "-5"], ok(count=-5), 0),
    (["--tag", "a", "--tag=b"], ok(tags=["a", "b"]), 0),
    (["--output", "a", "--output", "b"], ok(output="[b]"), 0),
    (["--tag="], ok(tags=[""]), 0),
    (["--ratio", "1.5"], ok(ratio="1.5"), 0),
    (["--ratio=.25"], ok(ratio="0.25"), 0),
    (["--ratio", "-2e3"], ok(ratio="-2000.0"), 0),
    (["f", "-v", "g"], ok(verbose=1, files=["f", "g"]), 0),
    (["-v", "f", "-o", "out", "g"],
     ok(verbose=1, output="[out]", files=["f", "g"]), 0),
    (["--tag", "a", "f", "--tag", "b"],
     ok(tags=["a", "b"], files=["f"]), 0),
    (["f", "-5"], ok(files=["f", "-5"]), 0),
    (["-5"], ok(files=["-5"]), 0),
    (["--count", "007"], ok(count=7), 0),
    (["--count", "-0"], ok(count=0), 0),
    (["--count", "9223372036854775807"],
     ok(count=9223372036854775807), 0),
    (["--count", "-9223372036854775808"],
     ok(count=-9223372036854775808), 0),
    (["-h"], "HELP\n", 0),
    (["--help"], "HELP\n", 0),
    (["-v", "-h"], "HELP\n", 0),
    (["-h", "--unknown"], "HELP\n", 0),
    (["--version"], "VERSION\n", 0),
    (["--output=a=b=c"], ok(output="[a=b=c]"), 0),
    (["a b"], ok(files=["a b"]), 0),
    ([""], ok(files=[""]), 0),
]
ERRORS = [
    (["-o"], 2), (["-o", "-v"], 2), (["-o", "--"], 2),
    (["--output"], 2), (["--output", "-v"], 2),
    (["--verb"], 1), (["--verbos"], 1), (["--unknown"], 1),
    (["--unknown=x"], 1), (["-x"], 1), (["-vx"], 1), (["-xv"], 1),
    (["---"], 1), (["---x"], 1), (["--=x"], 1), (["--="], 1),
    (["-v=2"], 4), (["--verbose=true"], 4), (["--quiet="], 4),
    (["--count", "9223372036854775808"], 3),
    (["--count", "-9223372036854775809"], 3),
    (["--count=+7"], 3), (["--count=7_000"], 3),
    (["--count= 7"], 3), (["--count=7 "], 3),
    (["--count=0x10"], 3), (["--count=3.5"], 3),
    (["--count="], 3), (["--count=abc"], 3),
    (["--ratio=inf"], 3), (["--ratio=nan"], 3),
    (["--ratio=1e999"], 3), (["--ratio=."], 3),
    (["--unknown", "-h"], 1), (["-o", "-h"], 2),
]
fails = 0
for argv, want, wantrc in CASES:
    r = subprocess.run([DRIVER] + argv, capture_output=True,
                       timeout=30)
    got = r.stdout.decode()
    if r.returncode != wantrc or got != want or r.stderr:
        fails += 1
        print("FAIL args %r rc=%d want %r got %r err %r"
              % (argv, r.returncode, want, got, r.stderr))
for argv, kind in ERRORS:
    r = subprocess.run([DRIVER] + argv, capture_output=True,
                       timeout=30)
    got = r.stdout.decode()
    if r.returncode != 2 or not got.startswith("ERR %d " % kind) \
            or r.stderr:
        fails += 1
        print("FAIL args-err %r rc=%d want kind %d got %r"
              % (argv, r.returncode, kind, got))
# The suggestion is part of the diagnostic contract.
r = subprocess.run([DRIVER, "--verbos"], capture_output=True, timeout=30)
if b"did you mean '--verbose'" not in r.stdout:
    fails += 1
    print("FAIL args suggestion: %r" % r.stdout)
total = len(CASES) + len(ERRORS) + 1
print("args differential: %d cases, %d failures" % (total, fails))
sys.exit(1 if fails else 0)
PYEOF
cat std/text.ache > "$T/ache-text-driver.ache"
cat >> "$T/ache-text-driver.ache" <<'EOF'

fn main() -> int {
    let mode = arg(1)
    let input = read_stdin()
    if mode == "center" {
        print(text_pad_center(input, parse_int(arg(2)), arg(3)))
        return 0
    }
    if mode == "wrap" {
        print(text_wrap(input, parse_int(arg(2))))
        return 0
    }
    if mode == "title" {
        print(text_title(input))
        return 0
    }
    if mode == "dedupe" {
        print(text_dedupe_lines(input))
        return 0
    }
    if mode == "count" {
        print(text_count_overlapping(input, arg(2)))
        return 0
    }
    return 2
}
EOF
check_diff "$T/ache-text-driver.ache"
emit_diff "$T/ache-text-driver.ache"
"$SEED" emit-c "$T/ache-text-driver.ache" > "$T/ache-text-driver.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-text-driver" "$T/ache-text-driver.c"
command -v python3 > /dev/null 2>&1 || { echo "FAIL text differential needs python3"; exit 1; }
python3 - "$T/ache-text-driver" <<'PYEOF' || { echo "FAIL text differential"; exit 1; }
import subprocess, sys, textwrap
DRIVER = sys.argv[1]
def run(argv, data):
    r = subprocess.run([DRIVER] + argv, input=data.encode(),
                       capture_output=True, timeout=30)
    return r
CASES = []
# center vs str.center (single-char pad, ASCII): exact agreement.
for s, w in [("hi", 5), ("hi", 6), ("hi", 7), ("x", 4), ("xxx", 4),
             ("xxxx", 5), ("hello", 3), ("hello", 5), ("", 5),
             ("hi", 0), ("hi", -3), ("a b", 7)]:
    CASES.append((["center", str(w), "*"], s, s.center(w, "*") + "\n"))
# Cycling multi-char pad is an Ache extension, pinned by hand.
CASES.append((["center", "7", "ab"], "hi", "abahiab\n"))
CASES.append((["center", "2", ""], "hi", "hi\n"))
# title vs str.title on ASCII: exact, quirks included.
for s in ["they're bill's friends", "don't STOP", "abc2def",
          "hello_world", "McDonald", "'quoted'", "hello-world",
          "2hello", "HELLO WORLD", "a/b c", ""]:
    CASES.append((["title"], s, s.title() + "\n"))
# wrap vs textwrap.fill where semantics agree (no hyphen break,
# no long-word fill difference, single spaces).
for s, w in [("hello world", 5), ("hello world", 11),
             ("a b c d e", 3), ("one", 3), ("hello world again", 10),
             ("the quick brown fox jumps", 10),
             ("hello extraordinarilylongword bye", 10),
             ("short verylongwordindeed", 10),
             ("abcdefghij", 4), ("x" * 100, 10)]:
    CASES.append((["wrap", str(w)], s,
                  textwrap.fill(s, w) + "\n"))
# Wrap divergences pinned by hand: whitespace collapse, no hyphen
# break, empty input.
CASES.append((["wrap", "10"], "a\tb c d e f", "a b c d e\nf\n"))
CASES.append((["wrap", "10"], "a well-known fact here",
              "a\nwell-known\nfact here\n"))
CASES.append((["wrap", "10"], "", "\n"))
CASES.append((["wrap", "10"], "   ", "\n"))
CASES.append((["wrap", "6"], "para one here\n\npara two here",
              "para\none\nher" + "e\npara\ntwo\nhere\n"))
# dedupe vs dict.fromkeys, trailing-newline rule pinned.
for s in ["a\nb\na\n", "a\n\nb\n\na\n", "a\na", "x\ny\nx\nz\ny\n",
          "a \na\na \n", "A\na\nA\n"]:
    lines = list(dict.fromkeys(s.splitlines()))
    want = "\n".join(lines) + ("\n" if s.endswith("\n") else "")
    CASES.append((["dedupe"], s, want + "\n"))
CASES.append((["dedupe"], "", "\n"))
CASES.append((["dedupe"], "\n", "\n\n"))
CASES.append((["dedupe"], "a\r\na\r\n", "a\n\n"))
CASES.append((["dedupe"], "a\rb\ra", "a\nb\n"))
# overlapping count, hand-pinned; empty needle matches builtin.
for s, sub, want in [("aaa", "aa", 2), ("aaaa", "aa", 3),
                     ("ababab", "aba", 2), ("abc", "", 4),
                     ("", "", 1), ("", "a", 0), ("hello", "l", 2)]:
    CASES.append((["count", sub], s, "%d\n" % want))
fails = 0
for argv, data, want in CASES:
    r = run(argv, data)
    got = r.stdout.decode()
    if r.returncode != 0 or got != want or r.stderr:
        fails += 1
        print("FAIL text %r %r rc=%d want %r got %r"
              % (argv, data, r.returncode, want, got))
# Traps: invalid width and empty pad exit 1 with a message.
for argv, data in [(["wrap", "0"], "hello"),
                   (["wrap", "-1"], "hello"),
                   (["center", "5", ""], "hi")]:
    r = run(argv, data)
    if r.returncode != 1 or not r.stderr:
        fails += 1
        print("FAIL text trap %r rc=%d err %r"
              % (argv, r.returncode, r.stderr))
total = len(CASES) + 3
print("text differential: %d cases, %d failures" % (total, fails))
sys.exit(1 if fails else 0)
PYEOF
# std/time.ache and std/path.ache are pure Ache with no main of
# their own; use is by concatenation, so the drivers below are the
# library plus a main. The time driver dispatches on argv; the
# python block diffs it against datetime/calendar/isocalendar
# where the semantics agree (years 1..9999, UTC, Monday weekday),
# and pins the divergences explicitly where they do not: strict
# ISO rejection past fromisoformat, sign-magnitude durations, and
# int64 duration extremes past timedelta. The path driver does
# the same against posixpath, pinning the collapsed "//" anchor
# and the no-cwd relative failures.
cat std/time.ache > "$T/ache-time-driver.ache"
cat >> "$T/ache-time-driver.ache" <<'EOF'

fn bool_int(b: bool) -> int {
    if b {
        return 1
    }
    return 0
}

fn main() -> int {
    let mode = arg(1)
    if mode == "civil" {
        let y = parse_int(arg(2))
        let m = parse_int(arg(3))
        let d = parse_int(arg(4))
        let days = time_days_from_civil(y, m, d)
        print(str(days) + " " + str(time_weekday(y, m, d)) + " " +
              str(time_day_of_year(y, m, d)) + " " +
              str(time_iso_year_from_days(days)) + " " +
              str(time_iso_week_from_days(days)) + " " +
              str(bool_int(time_is_leap(y))) + " " +
              str(time_days_in_month(y, m)) + " " +
              time_format_date(y, m, d))
        return 0
    }
    if mode == "days" {
        let z = parse_int(arg(2))
        let c = time_civil_from_days(z)
        print(time_format_date(c.year, c.month, c.day) + " " +
              str(time_weekday_from_days(z)))
        return 0
    }
    if mode == "epoch" {
        let micros = parse_int(arg(2))
        print("[" + time_format_iso(micros) + "]")
        return 0
    }
    if mode == "parse" {
        let p = time_parse_iso(arg(2))
        if p.ok {
            print("ok " + str(p.micros) + " " +
                  str(p.offset_minutes) + " " + str(bool_int(p.has_offset)) +
                  " [" + time_format_iso(p.micros) + "]")
        } else {
            print("err " + str(p.error_offset) + " " + p.error_message)
        }
        return 0
    }
    if mode == "duration" {
        let secs = parse_int(arg(2))
        print(time_format_duration(secs) + " " +
              time_format_duration_clock(secs))
        return 0
    }
    if mode == "duration_ms" {
        print(time_format_duration_ms(parse_int(arg(2))))
        return 0
    }
    if mode == "valid" {
        print(time_is_valid_date(parse_int(arg(2)),
                                 parse_int(arg(3)),
                                 parse_int(arg(4))))
        return 0
    }
    return 2
}
EOF
check_diff "$T/ache-time-driver.ache"
emit_diff "$T/ache-time-driver.ache"
"$SEED" emit-c "$T/ache-time-driver.ache" > "$T/ache-time-driver.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-time-driver" "$T/ache-time-driver.c"
command -v python3 > /dev/null 2>&1 || { echo "FAIL time differential needs python3"; exit 1; }
python3 - "$T/ache-time-driver" <<'PYEOF' || { echo "FAIL time differential"; exit 1; }
import calendar, subprocess, sys
from datetime import date, datetime, timedelta, timezone
DRIVER = sys.argv[1]
EPOCH = date(1970, 1, 1)
def run(argv):
    return subprocess.run([DRIVER] + argv, capture_output=True,
                          timeout=30)
CASES = []
# civil vs datetime/calendar/isocalendar: exact agreement.
for y, m, d in [(1970,1,1),(1969,12,31),(2000,2,29),(1900,3,1),
                (2100,3,1),(2400,2,29),(2024,2,29),(2027,1,1),
                (2021,1,1),(2019,12,30),(2020,12,31),(1,1,1),
                (9999,12,31),(1582,10,15),(4,2,29),(100,3,1),
                (400,2,29),(2023,12,31),(2024,12,31)]:
    dt = date(y, m, d)
    iso = dt.isocalendar()
    want = "%d %d %d %d %d %d %d %04d-%02d-%02d\n" % (
        (dt - EPOCH).days, dt.weekday(), dt.timetuple().tm_yday,
        iso[0], iso[1], 1 if calendar.isleap(y) else 0,
        calendar.monthrange(y, m)[1], y, m, d)
    CASES.append((["civil", str(y), str(m), str(d)], want))
    CASES.append((["days", str((dt - EPOCH).days)],
                  "%04d-%02d-%02d %d\n" % (y, m, d, dt.weekday())))
    CASES.append((["valid", str(y), str(m), str(d)], "1\n"))
for y, m, d in [(1900,2,29),(2100,2,29),(2023,2,29),(2027,13,1),
                (2027,0,10),(2027,1,0),(2027,1,32),(0,1,1),
                (10000,1,1),(2027,4,31)]:
    CASES.append((["valid", str(y), str(m), str(d)], "0\n"))
# epoch micros vs datetime: exact, fraction omitted when zero.
for micros in [0, -1, -1000000, 1, 2147483648000000,
               -62135596800000000, 253402300799999999,
               951825600000000, -11644473600000000,
               1709251199500000, -31539600000000]:
    dt = datetime(1970, 1, 1, tzinfo=timezone.utc) + \
        timedelta(microseconds=micros)
    text = "%04d-%02d-%02dT%02d:%02d:%02d" % (
        dt.year, dt.month, dt.day, dt.hour, dt.minute, dt.second)
    if dt.microsecond:
        text += ".%06d" % dt.microsecond
    CASES.append((["epoch", str(micros)], "[" + text + "Z]\n"))
# Outside years 1..9999 formatting is "", never wrapped.
for micros in [-62135596800000001, 253402300800000000]:
    CASES.append((["epoch", str(micros)], "[]\n"))
# parse: offsets convert to UTC, fraction right-pads.
def parsed(text, micros, offset, has):
    dt = datetime(1970, 1, 1, tzinfo=timezone.utc) + \
        timedelta(microseconds=micros)
    stamp = "%04d-%02d-%02dT%02d:%02d:%02d" % (
        dt.year, dt.month, dt.day, dt.hour, dt.minute, dt.second)
    if dt.microsecond:
        stamp += ".%06d" % dt.microsecond
    CASES.append((["parse", text],
                  "ok %d %d %d [%sZ]\n" % (micros, offset, has, stamp)))
parsed("1970-01-01", 0, 0, 0)
parsed("1970-01-01T00:00:00Z", 0, 0, 1)
parsed("1969-12-31T23:59:59.999999Z", -1, 0, 1)
parsed("2027-01-01T00:30:00+14:00", 1798713000000000, 840, 1)
parsed("2026-12-31T23:30:00-12:00", 1798803000000000, -720, 1)
parsed("2026-06-15T12:00:00+05:30", 1781505000000000, 330, 1)
parsed("2026-06-15t12:00z", 1781524800000000, 0, 1)
parsed("2024-02-29T23:59:59.5Z", 1709251199500000, 0, 1)
parsed("2026-01-01T00:00:00-00:00", 1767225600000000, 0, 1)
parsed("0001-01-01T00:00:00Z", -62135596800000000, 0, 1)
parsed("9999-12-31T23:59:59.999999Z", 253402300799999999, 0, 1)
# Parse rejects: strict profile, error offset pinned. Python
# accepts several of these (space separator, basic format,
# +0500, >6 fraction digits truncated); Ache refuses them.
REJECTS = [("", 0), ("garbage", 7), ("2027-2-3", 8),
           ("2027-02-30", 8), ("1900-02-29", 8),
           ("2027-13-01", 5), ("2027-01-00", 8),
           ("0000-01-01", 0), ("2027/01/01", 4),
           ("2027-01-01 00:00:00", 10), ("20270101", 8),
           ("2027-01-01T24:00:00", 11),
           ("2027-01-01T00:60:00", 14),
           ("2016-12-31T23:59:60Z", 17),
           ("2027-01-01T00:00:00.", 19),
           ("2027-01-01T00:00:00.1234567Z", 19),
           ("2027-01-01T00:00:00+24:00", 19),
           ("2027-01-01T00:00:00+00:60", 19),
           ("2027-01-01T00:00:00+0500", 24),
           ("2027-01-01T00:00:00Zjunk", 20),
           (" 2027-01-01", 0), ("2027-01-01 ", 10)]
for text, offset in REJECTS:
    CASES.append((["parse", text], ("err %d " % offset, True)))
# Durations: sign-magnitude, hand-pinned (timedelta differs).
for secs, want in [(0, "0s 00:00:00"), (1, "1s 00:00:01"),
                   (61, "1m1s 00:01:01"), (3661, "1h1m1s 01:01:01"),
                   (90061, "1d1h1m1s 25:01:01"),
                   (-61, "-1m1s -00:01:01"),
                   (-90061, "-1d1h1m1s -25:01:01"),
                   (86399, "23h59m59s 23:59:59"),
                   (1000000000000,
                    "11574074d1h46m40s 277777777:46:40"),
                   (9223372036854775807,
                    "106751991167300d15h30m7s 2562047788015215:30:07"),
                   (-9223372036854775808,
                    "-106751991167300d15h30m8s -2562047788015215:30:08")]:
    CASES.append((["duration", str(secs)], want + "\n"))
for ms, want in [(0, "0s"), (1, "0.001s"), (1500, "1.500s"),
                 (-500, "-0.500s"), (-1500, "-1.500s"),
                 (61001, "1m1.001s"), (3600001, "1h0.001s"),
                 (9223372036854775807, "106751991167d7h12m55.807s"),
                 (-9223372036854775808, "-106751991167d7h12m55.808s")]:
    CASES.append((["duration_ms", str(ms)], want + "\n"))
fails = 0
for argv, want in CASES:
    r = run(argv)
    got = r.stdout.decode()
    if isinstance(want, tuple):
        good = r.returncode == 0 and got.startswith(want[0]) \
            and not r.stderr
    else:
        good = r.returncode == 0 and got == want and not r.stderr
    if not good:
        fails += 1
        print("FAIL time %r rc=%d want %r got %r err %r"
              % (argv, r.returncode, want, got, r.stderr))
# Traps: invalid civil dates and out-of-range days exit 1.
for argv in [["civil", "2023", "2", "29"], ["civil", "0", "1", "1"],
             ["days", "-719163"], ["days", "2932897"]]:
    r = run(argv)
    if r.returncode != 1 or not r.stderr:
        fails += 1
        print("FAIL time trap %r rc=%d err %r"
              % (argv, r.returncode, r.stderr))
total = len(CASES) + 4
print("time differential: %d cases, %d failures" % (total, fails))
sys.exit(1 if fails else 0)
PYEOF
cat std/path.ache > "$T/ache-path-driver.ache"
cat >> "$T/ache-path-driver.ache" <<'EOF'

fn main() -> int {
    let mode = arg(1)
    if mode == "norm" {
        print("[" + path_normalize(arg(2)) + "]")
        return 0
    }
    if mode == "rel" {
        print("[" + path_relative(arg(2), arg(3)) + "]")
        return 0
    }
    if mode == "abs" {
        print(path_is_absolute(arg(2)))
        return 0
    }
    if mode == "ext" {
        print("[" + path_with_ext(arg(2), arg(3)) + "]")
        return 0
    }
    return 2
}
EOF
check_diff "$T/ache-path-driver.ache"
emit_diff "$T/ache-path-driver.ache"
"$SEED" emit-c "$T/ache-path-driver.ache" > "$T/ache-path-driver.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-path-driver" "$T/ache-path-driver.c"
command -v python3 > /dev/null 2>&1 || { echo "FAIL path differential needs python3"; exit 1; }
python3 - "$T/ache-path-driver" <<'PYEOF' || { echo "FAIL path differential"; exit 1; }
import posixpath, subprocess, sys
DRIVER = sys.argv[1]
def run(argv):
    return subprocess.run([DRIVER] + argv, capture_output=True,
                          timeout=30)
CASES = []
# normalize vs normpath: exact where Python has no "//" anchor.
for p in ["", ".", "./a", "a/./b", "a//b", "a/b/", "/", "///",
          "a/../b", "../a", "a/..", "a/../../b", "/../a",
          "/a/../../b", "a/b/../../..", ".hidden/../x",
          "a/..hidden/b", "..", "../..", "a/b/c", "/a/b",
          "a/.../b", ".../.."]:
    CASES.append((["norm", p], "[" + posixpath.normpath(p) + "]\n"))
# Pinned divergence: exactly-two-slashes collapses, unlike
# normpath's preserved "//" anchor.
for p, want in [("//", "/"), ("//a//b", "/a/b"), ("//..", "/")]:
    CASES.append((["norm", p], "[" + want + "]\n"))
# relative vs relpath on the lexical domain: both absolute, or
# both relative without leading "..". Outside it Python reads
# the cwd; those cases are pinned below instead.
for p, start in [("a/b/c", "a"), ("a/b", "a/c"), ("a", "a"),
                 ("/a", "/b/c"), ("a", "b"), (".", "a"),
                 ("/", "/a"), ("/a", "/"), ("a/../b", "a"),
                 ("ab/c", "a"), ("a/bc", "a/b"), ("", "a"),
                 ("a", ""), ("", ""), ("/a/b/c", "/a"),
                 ("a/b", "a/b/c/../../d")]:
    CASES.append((["rel", p, start],
                  "[" + posixpath.relpath(p or ".", start or ".")
                  + "]\n"))
# Equal leading ".." counts stay lexical; unequal counts and
# mixed absolute/relative have no lexical answer and give "".
for p, start, want in [("../a", "../b", "../a"),
                       ("../../a", "../../b", "../a"),
                       ("a", "../a", ""), ("../a", "a", ""),
                       ("/a", "b", ""), ("a", "/b", ""),
                       ("//a", "/a", ".")]:
    CASES.append((["rel", p, start], "[" + want + "]\n"))
for p, want in [("/a", 1), ("a", 0), ("", 0), ("//a", 1),
                (".", 0)]:
    CASES.append((["abs", p], "%d\n" % want))
# with_ext follows the builtin path_ext rule; hand-pinned.
for p, ext, want in [("docs/language.md", "txt",
                      "docs/language.txt"),
                     ("a.tar.gz", ".zip", "a.tar.zip"),
                     (".gitignore", ".txt", ".gitignore.txt"),
                     ("a.", "md", "a.md"),
                     ("a.md", "", "a"),
                     ("/a.md", "txt", "/a.txt"),
                     ("dir.x/file", "md", "dir.x/file.md"),
                     ("a/b/", "md", "a/b.md")]:
    CASES.append((["ext", p, ext], "[" + want + "]\n"))
fails = 0
for argv, want in CASES:
    r = run(argv)
    got = r.stdout.decode()
    if r.returncode != 0 or got != want or r.stderr:
        fails += 1
        print("FAIL path %r rc=%d want %r got %r err %r"
              % (argv, r.returncode, want, got, r.stderr))
# Traps: with_ext needs a file name.
for argv in [["ext", "/", "md"], ["ext", "", "md"],
             ["ext", "a/..", "md"]]:
    r = run(argv)
    if r.returncode != 1 or not r.stderr:
        fails += 1
        print("FAIL path trap %r rc=%d err %r"
              % (argv, r.returncode, r.stderr))
total = len(CASES) + 3
print("path differential: %d cases, %d failures" % (total, fails))
sys.exit(1 if fails else 0)
PYEOF
# std/hash.ache is pure Ache with no main of its own; use is by
# concatenation, so the driver below is the library plus a main
# that reads the input from stdin (argv cannot carry arbitrary
# bytes, and Ache strings cannot hold NUL, so the corpus is bytes
# 1..255, UTF-8 text, and the padding-boundary lengths). The
# python block diffs against hashlib, binascii.crc32, a hand-rolled
# FNV, and base64 with validate=True; the divergences are pinned
# explicitly: decoders here also reject nonzero trailing bits and
# the other alphabet's characters, where Python accepts both, and
# a decode that would produce a NUL byte traps.
cat std/hash.ache > "$T/ache-hash-driver.ache"
cat >> "$T/ache-hash-driver.ache" <<'EOF'

fn main() -> int {
    let mode = arg(1)
    let s = read_stdin()
    if mode == "sha256" {
        print(hash_sha256(s))
        return 0
    }
    if mode == "sha1" {
        print(hash_sha1(s))
        return 0
    }
    if mode == "crc32" {
        print(hash_crc32(s))
        return 0
    }
    if mode == "fnv" {
        print(str(hash_fnv1_32(s)) + " " + str(hash_fnv1a_32(s)) +
              " " + str(hash_fnv1_64(s)) + " " +
              str(hash_fnv1a_64(s)))
        return 0
    }
    if mode == "hexenc" {
        print("[" + hash_hex_encode(s) + "]")
        return 0
    }
    if mode == "hexdec" {
        print("[" + hash_hex_decode(s) + "]")
        return 0
    }
    if mode == "b64enc" {
        print("[" + hash_base64_encode(s) + "]")
        return 0
    }
    if mode == "b64dec" {
        print("[" + hash_base64_decode(s) + "]")
        return 0
    }
    if mode == "b64uenc" {
        print("[" + hash_base64url_encode(s) + "]")
        return 0
    }
    if mode == "b64udec" {
        print("[" + hash_base64url_decode(s) + "]")
        return 0
    }
    return 2
}
EOF
check_diff "$T/ache-hash-driver.ache"
emit_diff "$T/ache-hash-driver.ache"
"$SEED" emit-c "$T/ache-hash-driver.ache" > "$T/ache-hash-driver.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-hash-driver" "$T/ache-hash-driver.c"
command -v python3 > /dev/null 2>&1 || { echo "FAIL hash differential needs python3"; exit 1; }
python3 - "$T/ache-hash-driver" <<'PYEOF' || { echo "FAIL hash differential"; exit 1; }
import base64, binascii, hashlib, subprocess, sys
DRIVER = sys.argv[1]
def run(mode, data):
    return subprocess.run([DRIVER, mode], input=data,
                          capture_output=True, timeout=30)
def fnv(data, bits, a):
    h = 2166136261 if bits == 32 else 14695981039346656037
    p = 16777619 if bits == 32 else 1099511628211
    m = (1 << bits) - 1
    for c in data:
        if a:
            h = ((h ^ c) * p) & m
        else:
            h = ((h * p) & m) ^ c
    if bits == 64 and h >> 63:
        h -= 1 << 64
    return h
INPUTS = [b"", b"a", b"abc", b"hello world",
          b"The quick brown fox jumps over the lazy dog",
          "héllo wörld".encode(),
          bytes(range(1, 256)),
          b"\xff\x80\x01\x7f"]
for n in [54, 55, 56, 57, 63, 64, 65, 119, 120, 127, 128, 129,
          1000]:
    INPUTS.append(b"a" * n)
CASES = []
for data in INPUTS:
    CASES.append(("sha256", data,
                  hashlib.sha256(data).hexdigest() + "\n"))
    CASES.append(("sha1", data,
                  hashlib.sha1(data).hexdigest() + "\n"))
    CASES.append(("crc32", data,
                  "%d\n" % (binascii.crc32(data) & 0xffffffff)))
    CASES.append(("fnv", data, "%d %d %d %d\n" % (
        fnv(data, 32, False), fnv(data, 32, True),
        fnv(data, 64, False), fnv(data, 64, True))))
    CASES.append(("hexenc", data,
                  "[" + data.hex() + "]\n"))
    CASES.append(("b64enc", data, "[" +
                  base64.b64encode(data).decode() + "]\n"))
    CASES.append(("b64uenc", data, "[" +
                  base64.urlsafe_b64encode(data).decode() + "]\n"))
    if b"\x00" not in data:
        CASES.append(("hexdec", data.hex().encode(),
                      "[" + data.decode("latin1") + "]\n"))
        CASES.append(("hexdec", data.hex().upper().encode(),
                      "[" + data.decode("latin1") + "]\n"))
        CASES.append(("b64dec", base64.b64encode(data),
                      "[" + data.decode("latin1") + "]\n"))
        CASES.append(("b64udec", base64.urlsafe_b64encode(data),
                      "[" + data.decode("latin1") + "]\n"))
# RFC 4648 vectors, hand-pinned.
for raw, enc in [(b"", ""), (b"f", "Zg=="), (b"fo", "Zm8="),
                 (b"foo", "Zm9v"), (b"foob", "Zm9vYg=="),
                 (b"fooba", "Zm9vYmE="), (b"foobar", "Zm9vYmFy")]:
    CASES.append(("b64enc", raw, "[" + enc + "]\n"))
    CASES.append(("b64dec", enc.encode(),
                  "[" + raw.decode() + "]\n"))
fails = 0
for mode, data, want in CASES:
    r = run(mode, data)
    got = r.stdout.decode("latin1")
    if r.returncode != 0 or got != want or r.stderr:
        fails += 1
        print("FAIL hash %s %r rc=%d want %r got %r err %r"
              % (mode, data[:40], r.returncode, want[:80],
                 got[:80], r.stderr))
# Traps: strict decoding. Python accepts Zh== and Zm9= (nonzero
# trailing bits) and urlsafe_b64decode accepts +/; here both trap.
TRAPS = [("hexdec", b"0"), ("hexdec", b"zz"), ("hexdec", b"0x41"),
         ("hexdec", b"41 "), ("hexdec", b"00"),
         ("hexdec", b"4100"),
         ("b64dec", b"Zg"), ("b64dec", b"Zg==="),
         ("b64dec", b"===="), ("b64dec", b"Zg==Zg=="),
         ("b64dec", b"Zh=="), ("b64dec", b"Zm9="),
         ("b64dec", b"Zm 9v"), ("b64dec", b"Zm9-"),
         ("b64dec", b"AA=="), ("b64dec", b"AAA="),
         ("b64udec", b"+/8="), ("b64udec", b"Zg"),
         ("b64udec", b"Zh==")]
for mode, data in TRAPS:
    r = run(mode, data)
    if r.returncode != 1 or not r.stderr or r.stdout:
        fails += 1
        print("FAIL hash trap %s %r rc=%d out %r err %r"
              % (mode, data, r.returncode, r.stdout, r.stderr))
total = len(CASES) + len(TRAPS)
print("hash differential: %d cases, %d failures" % (total, fails))
sys.exit(1 if fails else 0)
PYEOF
# std/regex.ache is pure Ache with no main of its own; use is by
# concatenation, so the driver below is the library plus a main
# taking the mode and pattern from argv and the subject from stdin
# (stdin carries newlines argv cannot be trusted with). The
# python block diffs against the re module: spans and groups for
# search/match/fullmatch, spans for find_all, and re.subn for
# replace. The corpus is ASCII, where Python codepoint spans are
# byte spans; the divergences are pinned explicitly instead of
# hidden: matching here is bytewise with ASCII \d \w \s and
# boundaries (Python str patterns are Unicode-aware), and
# backreferences, lookahead, named groups and inline flags are
# compile errors here where Python accepts them. Pattern errors
# are values, printed as ERR lines and diffed, not traps.
cat std/regex.ache > "$T/ache-regex-driver.ache"
cat >> "$T/ache-regex-driver.ache" <<'EOF'

fn show_match(found: int) {
    if found != 1 {
        print(found)
        return
    }
    let mut out = "1"
    let mut i = 0
    while i <= regex_group_count() {
        out = out + " " + str(regex_span_start(i)) + " " +
            str(regex_span_end(i)) + " [" + regex_group(i) + "]"
        i = i + 1
    }
    print(out)
}

fn main() -> int {
    let mode = arg(1)
    let pattern = arg(2)
    let s = read_stdin()
    if regex_compile(pattern) == 0 {
        print("ERR " + str(regex_error_offset()) + " " +
            regex_error())
        return 0
    }
    if mode == "search" {
        show_match(regex_search(s))
        return 0
    }
    if mode == "match" {
        show_match(regex_match(s))
        return 0
    }
    if mode == "full" {
        show_match(regex_fullmatch(s))
        return 0
    }
    if mode == "findall" {
        let n = regex_find_all(s)
        let mut out = str(n)
        let mut i = 0
        while i < n {
            out = out + " " + str(regex_find_span_start(i)) + " " +
                str(regex_find_span_end(i)) + " [" +
                regex_find_item(i) + "]"
            i = i + 1
        }
        print(out)
        return 0
    }
    if mode == "replace" {
        let r = regex_replace(s, arg(3))
        print("[" + r + "] " + str(regex_replace_count()))
        return 0
    }
    return 2
}
EOF
check_diff "$T/ache-regex-driver.ache"
emit_diff "$T/ache-regex-driver.ache"
"$SEED" emit-c "$T/ache-regex-driver.ache" > "$T/ache-regex-driver.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-regex-driver" "$T/ache-regex-driver.c"
command -v python3 > /dev/null 2>&1 || { echo "FAIL regex differential needs python3"; exit 1; }
python3 - "$T/ache-regex-driver" <<'PYEOF' || { echo "FAIL regex differential"; exit 1; }
import re, subprocess, sys
DRIVER = sys.argv[1]
def run(argv, data):
    return subprocess.run([DRIVER] + argv, input=data.encode(),
                          capture_output=True, timeout=30)
def fmt_match(m):
    if m is None:
        return "0\n"
    out = "1"
    for i in range(0, (m.re.groups or 0) + 1):
        lo, hi = m.span(i)
        out += " %d %d [%s]" % (lo, hi, m.group(i) or "")
    return out + "\n"
CASES = []
def S(p, s): CASES.append(("search", p, s))
def M(p, s): CASES.append(("match", p, s))
def F(p, s): CASES.append(("full", p, s))
def A(p, s): CASES.append(("findall", p, s))
def R(p, s, r): CASES.append(("replace", p, s, r))
for p, s in [
    ("cat", "concatenate"), ("cat", "dog"), ("a.c", "abc"),
    ("a.c", "a\nc"), ("a.c", "a c"), (r"a\.c", "a.c"),
    (r"\d+", "abc123def"), (r"\w+", "  hi_1 !"),
    (r"\s+", "a \t b"), (r"\D+", "123abc456"),
    (r"\W+", "ab!!cd"), (r"\S+", "  hi there"),
    ("a*", "baaa"), ("a+", "baaa"), ("a?", "b"), ("a*?", "aaa"),
    ("a+?", "aaa"), ("<.*>", "<a><b>"), ("<.*?>", "<a><b>"),
    ("a{2,3}", "aaaa"), ("a{2,3}?", "aaaa"), ("a{2,}", "aaaa"),
    ("a{,2}", "aaaa"), ("a{2}", "aaaa"), ("(ab)+", "ababab"),
    ("a|ab", "ab"), ("ab|a", "ab"), ("[abc]+", "cabd"),
    ("[a-c]+", "xyzabc123"), ("[^a-c]+", "abcXYZ123"),
    ("[]a]+", "]a]b"), ("[a-]+", "a-a-b"), ("[-a]+", "-a-b"),
    ("[0-9a-f]+", "zz09afg"), ("[^0-9]+", "123abc456"),
    ("[.]", "a.b"), ("[*+?]+", "a*+?b"),
    ("[A-Z][a-z]+", "hello World"), ("^abc", "abcdef"),
    ("^abc", "xabc"), ("abc$", "xyzabc"), ("abc$", "abc\n"),
    ("abc$", "abc\n\n"), (r"abc\Z", "abc\n"), ("^$", ""),
    ("^$", "\n"), (r"\bcat\b", "the cat sat"),
    (r"\bcat\b", "concatenate"), (r"\Bcat", "concatenate"),
    ("^a|b$", "xb"), (r"\Aabc", "\nabc"), ("(cat|dog)s?", "dogs"),
    ("(a|ab)(c|bcd)", "abcd"), ("(a|ab)(c|bcd)(d*)", "abcd"),
    ("((a)(b))", "ab"), ("(a(b(c)))", "abc"), ("(a+)(a*)", "aaa"),
    ("(a+?)(a+)", "aaa"), ("(ab|a|b)+", "abab"),
    ("(?:ab)+c", "ababc"), ("(a)|(b)", "b"), ("(a)?b", "b"),
    ("(x*)y", "y"), ("()", "abc"), ("(a*)*", "b"),
    ("(a*)*", "aaa"), ("(a*?)*", "aaa"), ("((a*)*)*", "aaa"),
    ("(a*)+", "b"), ("(a|)*", "b"), ("a{0}", "aaa"),
    ("a{0,0}", "aaa"), ("(a{2}){2}", "aaaa"),
    ("x{3,5}?", "xxxxxx"), (r"[\d]+", "ab12"),
    (r"[^\d]+", "12ab34"), (r"[\w-]+", "a-b c"),
    (r"[]]", "a]b"), (r"[^]]+", "abc]d"), (r"a\+b", "a+b"),
    (r"\(x\)", "(x)"), (r"\x41+", "xAAAy"),
    ("colou?r", "color"), ("colou?r", "colour"),
    ("(foo|foobar|fo)", "foobar"), (".*", "hello"), (".*", ""),
    (".+", "\n"), ("a.c", "a\rc"), ("[a-cx-z]+", "mabxyzq"),
    ("([a-z]+)@([a-z.]+)", "x bob@mail.com y"),
    (r"(\d{4})-(\d{2})-(\d{2})", "on 2027-01-01 ok"),
    ("(a+?)+$", "aaaa"), ("(a*?)*", "aaa"),
    ("((a)|b)+", "abba"), ("^(a|b)*$", "abba"),
    ("^(a|b)*$", "abca"), ("z*", "abc"), ("", "abc"),
    ("|", "abc"), ("a|", "b"), ("|a", "b"),
    (r"[\]]+", "]]a"), (r"[\-]", "-"), (r"[\^]", "^"),
    ("a{,}", "a{,}"), ("a{x}", "a{x}"),
    # Catastrophic for a backtracker, linear here: the NFA must
    # answer no-match quickly instead of hanging.
    ("(a+)+$", "a" * 30 + "b"), ("(a|aa)+$", "a" * 30 + "b"),
    ("(a|a?)+$", "a" * 25 + "b"), ("(a+)+$", "a" * 30),
]:
    S(p, s)
for p, s in [("abc", "abcdef"), ("abc", "xabc"), ("a*", "baaa"),
             (r"\d+", "123abc"), ("a|ab", "ab")]:
    M(p, s)
for p, s in [("a|ab", "ab"), ("a+", "aaa"), ("a+", "aaab"),
             ("[a-z]+", "hello"), ("a*", ""), ("(a|b)*", "abba")]:
    F(p, s)
for p, s in [("a*", "baab"), (r"\d*", "a1b"),
             (r"\w+", "hello, world_1"), (".", "a\nb"),
             ("a|ab", "abab"), ("x*", "axx"),
             (r"\d+", "a1b22c333"), ("a*?", "aaa"),
             ("(ab)+", "ababab"), ("[aeiou]", "sequoia"),
             ("^a", "aaa"), ("a$", "aaa"), ("", "ab"),
             ("z*", "abz")]:
    A(p, s)
for p, s, r in [(r"\d+", "a1b22c", "#"), ("(a)(b)", "abab", r"\2\1"),
                ("x*", "axx", "-"), ("a*", "baab", "-"),
                (r"\s+", "a  b\tc", " "), ("(a+?)b", "aaab", r"[\1]"),
                (r"(\w+)@(\w+)", "bob@example", r"\g<2>@\g<1>"),
                ("a", "aaa", r"\\"), ("a", "aaa", r"\n"),
                ("(x)?y", "y", r"[\1]"), ("o", "foo bar", "0")]:
    R(p, s, r)
fails = 0
for case in CASES:
    mode, p, s = case[0], case[1], case[2]
    argv = [mode, p] + ([case[3]] if mode == "replace" else [])
    r = run(argv, s)
    got = r.stdout.decode()
    if mode == "search":
        want = fmt_match(re.search(p, s))
    elif mode == "match":
        want = fmt_match(re.match(p, s))
    elif mode == "full":
        want = fmt_match(re.fullmatch(p, s))
    elif mode == "findall":
        ms = list(re.finditer(p, s))
        want = str(len(ms))
        for m in ms:
            want += " %d %d [%s]" % (m.span()[0], m.span()[1],
                                     m.group())
        want += "\n"
    else:
        out, n = re.subn(p, case[3], s)
        want = "[%s] %d\n" % (out, n)
    if r.returncode != 0 or got != want or r.stderr:
        fails += 1
        print("FAIL regex %r want %r got %r rc=%d err %r"
              % (case, want, got, r.returncode, r.stderr))
# Pattern errors are values: ERR lines with a byte offset, pinned
# exactly. Python raises re.error for most of these; backreferences,
# named groups and inline flags are valid Python but outside this
# subset, and must say so instead of approximating.
ERRORS = [
    ("(", "ERR 0 unterminated group\n"),
    ("[a-", "ERR 0 unterminated character class\n"),
    ("a**", "ERR 2 multiple repeat\n"),
    ("*a", "ERR 0 nothing to repeat\n"),
    ("a\\", "ERR 1 trailing backslash\n"),
    ("[z-a]", "ERR 0 bad character range: start past end\n"),
    (r"[\d-x]",
     "ERR 0 bad character range: class escape as endpoint\n"),
    ("(?i)a",
     "ERR 0 unsupported group syntax: only (...) and (?:...)\n"),
    ("(?P<n>a)",
     "ERR 0 unsupported group syntax: only (...) and (?:...)\n"),
    (r"(\w+) \1",
     "ERR 6 backreferences are not supported "
     "(not a regular language)\n"),
    ("a{2,1}", "ERR 0 counted repeat minimum past maximum\n"),
    ("a)", "ERR 1 unbalanced parenthesis\n"),
    ("^*", "ERR 0 nothing to repeat\n"),
    (r"\q", "ERR 0 bad escape\n"),
]
for p, want in ERRORS:
    r = run(["search", p], "x")
    got = r.stdout.decode()
    if r.returncode != 0 or got != want or r.stderr:
        fails += 1
        print("FAIL regex error %r want %r got %r rc=%d err %r"
              % (p, want, got, r.returncode, r.stderr))
total = len(CASES) + len(ERRORS)
print("regex differential: %d cases, %d failures" % (total, fails))
sys.exit(1 if fails else 0)
PYEOF
# std/collections.ache is pure Ache with no main of its own; use
# is by concatenation, so the driver below is the library plus a
# main interpreting an op script from stdin (arg(1) picks the
# structure), printing "<ret> [<snapshot>]" per op so a mismatch
# localizes to one op. The python block generates seeded random
# scripts and diffs every line against collections.deque, heapq
# (with a sequence counter, pinning FIFO ties), an OrderedDict
# LRU model, a reference union-find (partition only; root identity
# is implementation-defined) and Python int as a bitset. The
# divergences are pinned explicitly: deque index/remove report
# absence as -1/false, priority ties are FIFO, bitset invert is
# width-bounded, and empty-pop style programmer errors trap --
# those are pinned in the trap table, one process each, calling
# the library directly through the driver's trap mode.
cat std/collections.ache > "$T/ache-collections-driver.ache"
cat >> "$T/ache-collections-driver.ache" <<'EOF'

fn bstr(b: bool) -> string {
    if b {
        return "1"
    }
    return "0"
}

fn snap_deque_int(d: int) -> string {
    let mut parts = split("", ",")
    let mut i = 0
    while i < deque_len(d) {
        push(parts, str(deque_int_get(d, i)))
        i += 1
    }
    return "[" + join(parts, " ") + "]"
}

fn snap_deque_str(d: int) -> string {
    let mut parts = split("", ",")
    let mut i = 0
    while i < deque_len(d) {
        push(parts, deque_str_get(d, i))
        i += 1
    }
    return "[" + join(parts, " ") + "]"
}

fn snap_lru(c: int) -> string {
    let mut parts = split("", ",")
    let mut i = 0
    while i < lru_len(c) {
        push(parts, lru_key_at(c, i) + "=" + str(lru_value_at(c, i)))
        i += 1
    }
    return "[" + join(parts, " ") + "] h=" + str(lru_hits(c)) +
        " m=" + str(lru_misses(c)) + " e=" + str(lru_evictions(c))
}

fn snap_bitset(h: int) -> string {
    let mut parts = split("", ",")
    let mut i = bitset_first(h)
    while i != -1 {
        push(parts, str(i))
        i = bitset_next(h, i)
    }
    return "[" + join(parts, " ") + "]"
}

fn snap_dsu(u: int) -> string {
    // Canonical partition: groups by root, members ascending,
    // groups ordered by first member.
    let n = dsu_len(u)
    let mut seen = bitset_new()
    let mut groups = split("", ",")
    let mut i = 0
    while i < n {
        if !bitset_test(seen, i) {
            let root = dsu_find(u, i)
            let mut members = split("", ",")
            let mut j = i
            while j < n {
                if dsu_find(u, j) == root {
                    push(members, str(j))
                    bitset_set_bit(seen, j)
                }
                j += 1
            }
            push(groups, join(members, ","))
        }
        i += 1
    }
    return "[" + join(groups, "|") + "] c=" + str(dsu_components(u))
}

// Trap cases call the library directly so the trap itself is what
// the suite observes: rc 1, message on stderr, nothing on stdout.
fn run_trap(name: string) -> int {
    if name == "deque_pop" {
        let d = deque_int_new(-1)
        print(deque_int_pop(d))
    } else if name == "deque_popleft" {
        let d = deque_int_new(-1)
        print(deque_int_popleft(d))
    } else if name == "deque_insert_full" {
        let d = deque_int_new(0)
        deque_int_insert(d, 0, 1)
    } else if name == "deque_bad_maxlen" {
        print(deque_int_new(-2))
    } else if name == "deque_get_oob" {
        let d = deque_int_new(-1)
        deque_int_append(d, 1)
        print(deque_int_get(d, 1))
    } else if name == "deque_bad_handle" {
        print(deque_len(99))
    } else if name == "deque_wrong_kind" {
        let d = deque_str_new(-1)
        deque_int_append(d, 1)
    } else if name == "deque_str_pop" {
        let d = deque_str_new(-1)
        print(deque_str_pop(d))
    } else if name == "heap_pop" {
        let h = heap_new()
        print(heap_pop(h))
    } else if name == "heap_peek" {
        let h = heap_new()
        print(heap_peek(h))
    } else if name == "heap_replace" {
        let h = heap_new()
        print(heap_replace(h, 1))
    } else if name == "heap_dirty_pop" {
        let h = heap_new()
        heap_load_add(h, 1)
        print(heap_pop(h))
    } else if name == "heap_wrong_kind" {
        let h = heap_new_pq()
        heap_push(h, 1)
    } else if name == "pq_pop" {
        let h = heap_new_pq()
        print(heap_pq_pop(h).item)
    } else if name == "pq_dirty_push" {
        let h = heap_new_pq()
        heap_pq_load_add(h, 1, "a")
        heap_pq_push(h, 2, "b")
    } else if name == "dsu_bad_new" {
        print(dsu_new(-1))
    } else if name == "dsu_bad_handle" {
        print(dsu_len(99))
    } else if name == "lru_bad_cap" {
        print(lru_new(-2))
    } else if name == "lru_bad_handle" {
        print(lru_len(99))
    } else if name == "bitset_neg_set" {
        let b = bitset_new()
        bitset_set_bit(b, -1)
    } else if name == "bitset_neg_test" {
        let b = bitset_new()
        print(bitset_test(b, -64))
    } else if name == "bitset_neg_invert" {
        let b = bitset_new()
        bitset_invert(b, -1)
    } else if name == "bitset_bad_handle" {
        print(bitset_count(99))
    } else {
        return 2
    }
    return 0
}

fn main() -> int {
    let mode = arg(1)
    if mode == "trap" {
        return run_trap(arg(2))
    }
    let lines = split(read_stdin(), "\n")
    let mut d = 0
    let mut h = 0
    let mut u = 0
    let mut c = 0
    let mut ba = 0
    let mut bb = 0
    if mode == "bitset" {
        ba = bitset_new()
        bb = bitset_new()
    }
    let mut li = 0
    while li < len(lines) {
        let t = fields(lines[li])
        if len(t) > 0 {
            let op = t[0]
            if mode == "deque" {
                if op == "init" {
                    d = deque_int_new(parse_int(t[1]))
                    print("- " + snap_deque_int(d))
                } else if op == "append" {
                    deque_int_append(d, parse_int(t[1]))
                    print("- " + snap_deque_int(d))
                } else if op == "appendleft" {
                    deque_int_appendleft(d, parse_int(t[1]))
                    print("- " + snap_deque_int(d))
                } else if op == "pop" {
                    if deque_len(d) == 0 {
                        print("ERR " + snap_deque_int(d))
                    } else {
                        print(str(deque_int_pop(d)) + " " +
                              snap_deque_int(d))
                    }
                } else if op == "popleft" {
                    if deque_len(d) == 0 {
                        print("ERR " + snap_deque_int(d))
                    } else {
                        print(str(deque_int_popleft(d)) + " " +
                              snap_deque_int(d))
                    }
                } else if op == "get" {
                    let idx = parse_int(t[1])
                    let mut norm = idx
                    if norm < 0 {
                        norm += deque_len(d)
                    }
                    if norm < 0 || norm >= deque_len(d) {
                        print("ERR " + snap_deque_int(d))
                    } else {
                        print(str(deque_int_get(d, idx)) + " " +
                              snap_deque_int(d))
                    }
                } else if op == "set" {
                    let idx = parse_int(t[1])
                    let mut norm = idx
                    if norm < 0 {
                        norm += deque_len(d)
                    }
                    if norm < 0 || norm >= deque_len(d) {
                        print("ERR " + snap_deque_int(d))
                    } else {
                        deque_int_set(d, idx, parse_int(t[2]))
                        print("- " + snap_deque_int(d))
                    }
                } else if op == "insert" {
                    if deque_maxlen(d) >= 0 &&
                       deque_len(d) >= deque_maxlen(d) {
                        print("ERR " + snap_deque_int(d))
                    } else {
                        deque_int_insert(d, parse_int(t[1]),
                                         parse_int(t[2]))
                        print("- " + snap_deque_int(d))
                    }
                } else if op == "rotate" {
                    deque_rotate(d, parse_int(t[1]))
                    print("- " + snap_deque_int(d))
                } else if op == "reverse" {
                    deque_reverse(d)
                    print("- " + snap_deque_int(d))
                } else if op == "clear" {
                    deque_clear(d)
                    print("- " + snap_deque_int(d))
                } else if op == "index" {
                    print(str(deque_int_index(d, parse_int(t[1]))) +
                          " " + snap_deque_int(d))
                } else if op == "count" {
                    print(str(deque_int_count(d, parse_int(t[1]))) +
                          " " + snap_deque_int(d))
                } else if op == "remove" {
                    print(bstr(deque_int_remove(d, parse_int(t[1]))) +
                          " " + snap_deque_int(d))
                } else if op == "extend_self" {
                    deque_int_extend(d, d)
                    print("- " + snap_deque_int(d))
                } else if op == "extendleft_self" {
                    deque_int_extendleft(d, d)
                    print("- " + snap_deque_int(d))
                } else if op == "copy_eq" {
                    let cp = deque_copy(d)
                    print(bstr(deque_equal(d, cp)) + " " +
                          snap_deque_int(d))
                } else {
                    return 2
                }
            } else if mode == "deque_str" {
                if op == "init" {
                    d = deque_str_new(parse_int(t[1]))
                    print("- " + snap_deque_str(d))
                } else if op == "append" {
                    deque_str_append(d, t[1])
                    print("- " + snap_deque_str(d))
                } else if op == "appendleft" {
                    deque_str_appendleft(d, t[1])
                    print("- " + snap_deque_str(d))
                } else if op == "pop" {
                    if deque_len(d) == 0 {
                        print("ERR " + snap_deque_str(d))
                    } else {
                        print(deque_str_pop(d) + " " +
                              snap_deque_str(d))
                    }
                } else if op == "popleft" {
                    if deque_len(d) == 0 {
                        print("ERR " + snap_deque_str(d))
                    } else {
                        print(deque_str_popleft(d) + " " +
                              snap_deque_str(d))
                    }
                } else if op == "rotate" {
                    deque_rotate(d, parse_int(t[1]))
                    print("- " + snap_deque_str(d))
                } else if op == "index" {
                    print(str(deque_str_index(d, t[1])) + " " +
                          snap_deque_str(d))
                } else if op == "remove" {
                    print(bstr(deque_str_remove(d, t[1])) + " " +
                          snap_deque_str(d))
                } else if op == "extend_self" {
                    deque_str_extend(d, d)
                    print("- " + snap_deque_str(d))
                } else if op == "clear" {
                    deque_clear(d)
                    print("- " + snap_deque_str(d))
                } else {
                    return 2
                }
            } else if mode == "heap" {
                if op == "init" {
                    h = heap_new()
                    print("- len=0")
                } else if op == "push" {
                    heap_push(h, parse_int(t[1]))
                    print("- len=" + str(heap_len(h)) + " peek=" +
                          str(heap_peek(h)))
                } else if op == "load" {
                    heap_load_add(h, parse_int(t[1]))
                    print("- len=" + str(heap_len(h)))
                } else if op == "heapify" {
                    heap_heapify(h)
                    if heap_len(h) == 0 {
                        print("- len=0")
                    } else {
                        print("- len=" + str(heap_len(h)) + " peek=" +
                              str(heap_peek(h)))
                    }
                } else if op == "pop" {
                    if heap_len(h) == 0 {
                        print("ERR len=0")
                    } else {
                        let v = heap_pop(h)
                        if heap_len(h) == 0 {
                            print(str(v) + " len=0")
                        } else {
                            print(str(v) + " len=" +
                                  str(heap_len(h)) + " peek=" +
                                  str(heap_peek(h)))
                        }
                    }
                } else if op == "pushpop" {
                    let v = heap_pushpop(h, parse_int(t[1]))
                    if heap_len(h) == 0 {
                        print(str(v) + " len=0")
                    } else {
                        print(str(v) + " len=" + str(heap_len(h)) +
                              " peek=" + str(heap_peek(h)))
                    }
                } else if op == "replace" {
                    if heap_len(h) == 0 {
                        print("ERR len=0")
                    } else {
                        let v = heap_replace(h, parse_int(t[1]))
                        print(str(v) + " len=" + str(heap_len(h)) +
                              " peek=" + str(heap_peek(h)))
                    }
                } else if op == "drain" {
                    let mut parts = split("", ",")
                    while heap_len(h) > 0 {
                        push(parts, str(heap_pop(h)))
                    }
                    print("[" + join(parts, " ") + "] len=0")
                } else if op == "clear" {
                    heap_clear(h)
                    print("- len=0")
                } else {
                    return 2
                }
            } else if mode == "pq" {
                if op == "init" {
                    h = heap_new_pq()
                    print("- len=0")
                } else if op == "push" {
                    heap_pq_push(h, parse_int(t[1]), t[2])
                    let e = heap_pq_peek(h)
                    print("- len=" + str(heap_len(h)) + " peek=" +
                          str(e.priority) + ":" + e.item)
                } else if op == "load" {
                    heap_pq_load_add(h, parse_int(t[1]), t[2])
                    print("- len=" + str(heap_len(h)))
                } else if op == "heapify" {
                    heap_heapify(h)
                    if heap_len(h) == 0 {
                        print("- len=0")
                    } else {
                        let e = heap_pq_peek(h)
                        print("- len=" + str(heap_len(h)) + " peek=" +
                              str(e.priority) + ":" + e.item)
                    }
                } else if op == "pop" {
                    if heap_len(h) == 0 {
                        print("ERR len=0")
                    } else {
                        let e = heap_pq_pop(h)
                        if heap_len(h) == 0 {
                            print(str(e.priority) + ":" + e.item +
                                  " len=0")
                        } else {
                            let p = heap_pq_peek(h)
                            print(str(e.priority) + ":" + e.item +
                                  " len=" + str(heap_len(h)) +
                                  " peek=" + str(p.priority) + ":" +
                                  p.item)
                        }
                    }
                } else if op == "pushpop" {
                    let e = heap_pq_pushpop(h, parse_int(t[1]), t[2])
                    if heap_len(h) == 0 {
                        print(str(e.priority) + ":" + e.item +
                              " len=0")
                    } else {
                        let p = heap_pq_peek(h)
                        print(str(e.priority) + ":" + e.item +
                              " len=" + str(heap_len(h)) + " peek=" +
                              str(p.priority) + ":" + p.item)
                    }
                } else if op == "replace" {
                    if heap_len(h) == 0 {
                        print("ERR len=0")
                    } else {
                        let e = heap_pq_replace(h, parse_int(t[1]),
                                                t[2])
                        let p = heap_pq_peek(h)
                        print(str(e.priority) + ":" + e.item +
                              " len=" + str(heap_len(h)) + " peek=" +
                              str(p.priority) + ":" + p.item)
                    }
                } else if op == "drain" {
                    let mut parts = split("", ",")
                    while heap_len(h) > 0 {
                        let e = heap_pq_pop(h)
                        push(parts, str(e.priority) + ":" + e.item)
                    }
                    print("[" + join(parts, " ") + "] len=0")
                } else if op == "clear" {
                    heap_clear(h)
                    print("- len=0")
                } else {
                    return 2
                }
            } else if mode == "dsu" {
                if op == "init" {
                    u = dsu_new(parse_int(t[1]))
                    print("- " + snap_dsu(u))
                } else if op == "add" {
                    print(str(dsu_add(u)) + " " + snap_dsu(u))
                } else if op == "ensure" {
                    print(bstr(dsu_ensure(u, parse_int(t[1]))) + " " +
                          snap_dsu(u))
                } else if op == "union" {
                    print(bstr(dsu_union(u, parse_int(t[1]),
                                        parse_int(t[2]))) + " " +
                          snap_dsu(u))
                } else if op == "connected" {
                    print(bstr(dsu_connected(u, parse_int(t[1]),
                                            parse_int(t[2]))) + " " +
                          snap_dsu(u))
                } else if op == "find" {
                    let x = parse_int(t[1])
                    let r = dsu_find(u, x)
                    let mut ok = 0
                    if r >= 0 && dsu_find(u, r) == r {
                        ok = 1
                    }
                    print(bstr(r >= 0) + "/" + str(ok) + " " +
                          snap_dsu(u))
                } else if op == "size" {
                    print(str(dsu_component_size(u,
                                                 parse_int(t[1]))) +
                          " " + snap_dsu(u))
                } else if op == "clear" {
                    dsu_clear(u)
                    print("- " + snap_dsu(u))
                } else {
                    return 2
                }
            } else if mode == "lru" {
                if op == "init" {
                    c = lru_new(parse_int(t[1]))
                    print("- " + snap_lru(c))
                } else if op == "get" {
                    let r = lru_get(c, t[1])
                    print(bstr(r.found) + ":" + str(r.value) + " " +
                          snap_lru(c))
                } else if op == "peek" {
                    let r = lru_peek(c, t[1])
                    print(bstr(r.found) + ":" + str(r.value) + " " +
                          snap_lru(c))
                } else if op == "put" {
                    print(bstr(lru_put(c, t[1], parse_int(t[2]))) +
                          " " + snap_lru(c))
                } else if op == "has" {
                    print(bstr(lru_has(c, t[1])) + " " + snap_lru(c))
                } else if op == "remove" {
                    print(bstr(lru_remove(c, t[1])) + " " +
                          snap_lru(c))
                } else if op == "clear" {
                    lru_clear(c)
                    print("- " + snap_lru(c))
                } else {
                    return 2
                }
            } else if mode == "bitset" {
                if op == "set" {
                    bitset_set_bit(ba, parse_int(t[1]))
                    print("- " + snap_bitset(ba))
                } else if op == "clear_bit" {
                    bitset_clear_bit(ba, parse_int(t[1]))
                    print("- " + snap_bitset(ba))
                } else if op == "flip" {
                    bitset_flip_bit(ba, parse_int(t[1]))
                    print("- " + snap_bitset(ba))
                } else if op == "test" {
                    print(bstr(bitset_test(ba, parse_int(t[1]))) +
                          " " + snap_bitset(ba))
                } else if op == "setb" {
                    bitset_set_bit(bb, parse_int(t[1]))
                    print("- " + snap_bitset(ba) + " b=" +
                          snap_bitset(bb))
                } else if op == "clearb" {
                    bitset_clear(bb)
                    print("- " + snap_bitset(ba) + " b=" +
                          snap_bitset(bb))
                } else if op == "and" {
                    bitset_and(ba, ba, bb)
                    print("- " + snap_bitset(ba))
                } else if op == "or" {
                    bitset_or(ba, ba, bb)
                    print("- " + snap_bitset(ba))
                } else if op == "xor" {
                    bitset_xor(ba, ba, bb)
                    print("- " + snap_bitset(ba))
                } else if op == "andnot" {
                    bitset_andnot(ba, ba, bb)
                    print("- " + snap_bitset(ba))
                } else if op == "invert" {
                    bitset_invert(ba, parse_int(t[1]))
                    print("- " + snap_bitset(ba))
                } else if op == "count" {
                    print(str(bitset_count(ba)) + " " +
                          snap_bitset(ba))
                } else if op == "all" {
                    print(bstr(bitset_all(ba, parse_int(t[1]))) +
                          " " + snap_bitset(ba))
                } else if op == "subset" {
                    print(bstr(bitset_subset(ba, bb)) + " " +
                          snap_bitset(ba))
                } else if op == "disjoint" {
                    print(bstr(bitset_disjoint(ba, bb)) + " " +
                          snap_bitset(ba))
                } else if op == "clear" {
                    bitset_clear(ba)
                    print("- " + snap_bitset(ba))
                } else if op == "tostr" {
                    print(bitset_to_string(ba) + " " +
                          snap_bitset(ba))
                } else {
                    return 2
                }
            } else {
                return 2
            }
        }
        li += 1
    }
    return 0
}
EOF
check_diff "$T/ache-collections-driver.ache"
emit_diff "$T/ache-collections-driver.ache"
"$SEED" emit-c "$T/ache-collections-driver.ache" > "$T/ache-collections-driver.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-collections-driver" "$T/ache-collections-driver.c"
command -v python3 > /dev/null 2>&1 || { echo "FAIL collections differential needs python3"; exit 1; }
python3 - "$T/ache-collections-driver" <<'PYEOF' || { echo "FAIL collections differential"; exit 1; }
import heapq, random, subprocess, sys
from collections import deque, OrderedDict
DRIVER = sys.argv[1]
fails = 0
total = 0

def run_script(mode, ops, want_lines, label):
    global fails, total
    total += 1
    script = "\n".join(ops) + "\n"
    r = subprocess.run([DRIVER, mode], input=script.encode(),
                       capture_output=True, timeout=30)
    got = r.stdout.decode().splitlines()
    if r.returncode != 0 or r.stderr or got != want_lines:
        fails += 1
        print("FAIL collections %s %s rc=%d err %r" %
              (mode, label, r.returncode, r.stderr[:200]))
        for i in range(max(len(got), len(want_lines))):
            g = got[i] if i < len(got) else "<missing>"
            w = want_lines[i] if i < len(want_lines) else "<extra>"
            if g != w:
                print("  op %d %r want %r got %r" %
                      (i, ops[i] if i < len(ops) else "?", w, g))
                break

def snap_list(xs):
    return "[" + " ".join(str(x) for x in xs) + "]"

# ---- deque (int) ----
def deque_script(rng, maxlen, nops):
    d = deque(maxlen=None if maxlen < 0 else maxlen)
    ops = ["init %d" % maxlen]
    want = ["- []"]
    for _ in range(nops):
        r = rng.random()
        if r < 0.30:
            v = rng.randrange(10)
            ops.append("append %d" % v); d.append(v); ret = "-"
        elif r < 0.50:
            v = rng.randrange(10)
            ops.append("appendleft %d" % v); d.appendleft(v); ret = "-"
        elif r < 0.62:
            ops.append("pop")
            ret = str(d.pop()) if d else "ERR"
        elif r < 0.74:
            ops.append("popleft")
            ret = str(d.popleft()) if d else "ERR"
        elif r < 0.78:
            k = rng.randrange(-7, 8)
            ops.append("rotate %d" % k); d.rotate(k); ret = "-"
        elif r < 0.81:
            ops.append("reverse"); d.reverse(); ret = "-"
        elif r < 0.85:
            v = rng.randrange(10)
            ops.append("index %d" % v)
            ret = str(d.index(v)) if v in d else "-1"
        elif r < 0.88:
            v = rng.randrange(10)
            ops.append("count %d" % v); ret = str(d.count(v))
        elif r < 0.92:
            v = rng.randrange(10)
            ops.append("remove %d" % v)
            if v in d:
                d.remove(v); ret = "1"
            else:
                ret = "0"
        elif r < 0.95:
            i = rng.randrange(-len(d) - 2, len(d) + 3)
            v = rng.randrange(10)
            ops.append("insert %d %d" % (i, v))
            if maxlen >= 0 and len(d) >= maxlen:
                ret = "ERR"
            else:
                d.insert(i, v); ret = "-"
        elif r < 0.97:
            i = rng.randrange(-len(d) - 2, len(d) + 2)
            ops.append("get %d" % i)
            try:
                ret = str(d[i])
            except IndexError:
                ret = "ERR"
        elif r < 0.98:
            ops.append("extend_self"); d.extend(list(d)); ret = "-"
        elif r < 0.99:
            ops.append("extendleft_self")
            d.extendleft(list(d)); ret = "-"
        else:
            ops.append("copy_eq"); ret = "1"
        want.append("%s %s" % (ret, snap_list(d)))
    ops.append("clear"); want.append("- []")
    return ops, want

for si, maxlen in enumerate([-1, 0, 1, 2, 3, 8, -1, 5]):
    rng = random.Random(20270101 + si)
    ops, want = deque_script(rng, maxlen, 200)
    run_script("deque", ops, want, "random%d" % si)

# Hand: growth while wrapped, rotate extremes, self-extend bounded.
ops = ["init -1"] + ["append %d" % i for i in range(20)] + \
      ["popleft"] * 15 + ["append %d" % i for i in range(20, 40)] + \
      ["rotate 9223372036854775807", "rotate -9223372036854775808",
       "get -1", "get 0", "insert -100 99", "insert 100 98",
       "index 99", "remove 99", "copy_eq"]
d = deque()
want = ["- []"]
for i in range(20):
    d.append(i); want.append("- " + snap_list(d))
for _ in range(15):
    v = d.popleft(); want.append("%d %s" % (v, snap_list(d)))
for i in range(20, 40):
    d.append(i); want.append("- " + snap_list(d))
d.rotate(9223372036854775807); want.append("- " + snap_list(d))
d.rotate(-9223372036854775808); want.append("- " + snap_list(d))
want.append("%d %s" % (d[-1], snap_list(d)))
want.append("%d %s" % (d[0], snap_list(d)))
d.insert(-100, 99); want.append("- " + snap_list(d))
d.insert(100, 98); want.append("- " + snap_list(d))
want.append("%d %s" % (d.index(99), snap_list(d)))
d.remove(99); want.append("1 " + snap_list(d))
want.append("1 " + snap_list(d))
run_script("deque", ops, want, "hand-wrap")

for maxlen, seq in [(3, [1, 2]), (3, [1, 2, 3]), (0, [1]), (1, [7])]:
    for ext in ["extend_self", "extendleft_self"]:
        d = deque(seq, maxlen=maxlen)
        ops = ["init %d" % maxlen] + ["append %d" % v for v in seq]
        dd = deque(maxlen=maxlen)
        want = ["- []"]
        for v in seq:
            dd.append(v); want.append("- " + snap_list(dd))
        if ext == "extend_self":
            dd.extend(list(dd))
        else:
            dd.extendleft(list(dd))
        ops.append(ext); want.append("- " + snap_list(dd))
        run_script("deque", ops, want, "self-%s-%d" % (ext, maxlen))

# ---- deque (string) ----
def deque_str_script(rng, maxlen, nops):
    pool = ["a", "bb", "ccc", "a", "x"]
    d = deque(maxlen=None if maxlen < 0 else maxlen)
    ops = ["init %d" % maxlen]; want = ["- []"]
    for _ in range(nops):
        r = rng.random()
        if r < 0.35:
            v = rng.choice(pool)
            ops.append("append " + v); d.append(v); ret = "-"
        elif r < 0.55:
            v = rng.choice(pool)
            ops.append("appendleft " + v); d.appendleft(v); ret = "-"
        elif r < 0.70:
            ops.append("pop"); ret = d.pop() if d else "ERR"
        elif r < 0.85:
            ops.append("popleft"); ret = d.popleft() if d else "ERR"
        elif r < 0.90:
            k = rng.randrange(-5, 6)
            ops.append("rotate %d" % k); d.rotate(k); ret = "-"
        elif r < 0.95:
            v = rng.choice(pool)
            ops.append("index " + v)
            ret = str(d.index(v)) if v in d else "-1"
        else:
            v = rng.choice(pool)
            ops.append("remove " + v)
            if v in d:
                d.remove(v); ret = "1"
            else:
                ret = "0"
        want.append("%s %s" % (ret, snap_list(d)))
    return ops, want

for si, maxlen in enumerate([-1, 3, 0]):
    rng = random.Random(20270201 + si)
    ops, want = deque_str_script(rng, maxlen, 150)
    run_script("deque_str", ops, want, "random%d" % si)

# ---- heap (int) ----
def heap_line(ret, h):
    if h:
        return "%s len=%d peek=%d" % (ret, len(h), h[0])
    return "%s len=0" % ret

# Bulk loads come in bursts followed by heapify: touching a dirty
# heap any other way traps in the library, by design.
def heap_script2(rng, nops):
    h = []
    ops = ["init"]; want = ["- len=0"]
    i = 0
    while i < nops:
        r = rng.random()
        if r < 0.15:
            # bulk load burst then heapify
            for _ in range(rng.randrange(1, 8)):
                v = rng.randrange(-5, 20)
                ops.append("load %d" % v); h.append(v)
                want.append("- len=%d" % len(h)); i += 1
            ops.append("heapify"); heapq.heapify(h)
            want.append(heap_line("-", h)); i += 1
            continue
        if r < 0.55:
            v = rng.choice([rng.randrange(-5, 20), -9223372036854775808,
                            9223372036854775807, 0])
            ops.append("push %d" % v); heapq.heappush(h, v)
            want.append(heap_line("-", h))
        elif r < 0.75:
            ops.append("pop")
            want.append(heap_line(str(heapq.heappop(h)), h) if h
                        else "ERR len=0")
        elif r < 0.85:
            v = rng.randrange(-5, 20)
            ops.append("pushpop %d" % v)
            want.append(heap_line(str(heapq.heappushpop(h, v)), h))
        elif r < 0.95:
            v = rng.randrange(-5, 20)
            ops.append("replace %d" % v)
            want.append(heap_line(str(heapq.heapreplace(h, v)), h)
                        if h else "ERR len=0")
        else:
            ops.append("clear"); h = []
            want.append("- len=0")
        i += 1
    ops.append("drain")
    out = []
    while h:
        out.append(heapq.heappop(h))
    want.append("%s len=0" % snap_list(out))
    return ops, want

for si in range(6):
    rng = random.Random(20270301 + si)
    ops, want = heap_script2(rng, 200)
    run_script("heap", ops, want, "random%d" % si)

# ---- priority queue: oracle (prio, seq, item), FIFO ties ----
def pq_line(ret, h):
    if h:
        return "%s len=%d peek=%d:%s" % (ret, len(h), h[0][0], h[0][2])
    return "%s len=0" % ret

def pq_script(rng, nops):
    h = []; seq = 0
    ops = ["init"]; want = ["- len=0"]
    i = 0
    while i < nops:
        r = rng.random()
        if r < 0.15:
            for _ in range(rng.randrange(1, 8)):
                p = rng.randrange(4); it = rng.choice("abcdef")
                ops.append("load %d %s" % (p, it))
                h.append((p, seq, it)); seq += 1
                want.append("- len=%d" % len(h)); i += 1
            ops.append("heapify"); heapq.heapify(h)
            want.append(pq_line("-", h)); i += 1
            continue
        if r < 0.55:
            p = rng.randrange(4); it = rng.choice("abcdef")
            ops.append("push %d %s" % (p, it))
            heapq.heappush(h, (p, seq, it)); seq += 1
            want.append(pq_line("-", h))
        elif r < 0.75:
            ops.append("pop")
            if h:
                e = heapq.heappop(h)
                want.append(pq_line("%d:%s" % (e[0], e[2]), h))
            else:
                want.append("ERR len=0")
        elif r < 0.85:
            p = rng.randrange(4); it = rng.choice("abcdef")
            ops.append("pushpop %d %s" % (p, it))
            e = heapq.heappushpop(h, (p, seq, it)); seq += 1
            want.append(pq_line("%d:%s" % (e[0], e[2]), h))
        elif r < 0.95:
            p = rng.randrange(4); it = rng.choice("abcdef")
            ops.append("replace %d %s" % (p, it))
            if h:
                e = heapq.heapreplace(h, (p, seq, it)); seq += 1
                want.append(pq_line("%d:%s" % (e[0], e[2]), h))
            else:
                want.append("ERR len=0")
        else:
            ops.append("clear"); h = []; seq = 0
            want.append("- len=0")
        i += 1
    ops.append("drain")
    out = []
    while h:
        e = heapq.heappop(h); out.append("%d:%s" % (e[0], e[2]))
    want.append("%s len=0" % snap_list(out))
    return ops, want

for si in range(6):
    rng = random.Random(20270401 + si)
    ops, want = pq_script(rng, 200)
    run_script("pq", ops, want, "random%d" % si)

# Tie torture: equal priorities, reverse-alpha items -> FIFO.
ops = ["init", "push 1 b", "push 1 a", "push 1 c", "drain"]
want = ["- len=0", "- len=1 peek=1:b", "- len=2 peek=1:b",
        "- len=3 peek=1:b", "[1:b 1:a 1:c] len=0"]
run_script("pq", ops, want, "tie-fifo")

# ---- DSU: partition oracle ----
class UF:
    def __init__(self, n):
        self.p = list(range(n)); self.s = [1] * n; self.c = n
    def find(self, x):
        if not 0 <= x < len(self.p):
            return -1
        r = x
        while self.p[r] != r:
            r = self.p[r]
        while self.p[x] != r:
            self.p[x], x = r, self.p[x]
        return r
    def union(self, a, b):
        if not (0 <= a < len(self.p) and 0 <= b < len(self.p)):
            return 0
        ra, rb = self.find(a), self.find(b)
        if ra == rb:
            return 0
        if self.s[ra] < self.s[rb] or \
           (self.s[ra] == self.s[rb] and rb < ra):
            ra, rb = rb, ra
        self.p[rb] = ra; self.s[ra] += self.s[rb]; self.s[rb] = 0
        self.c -= 1
        return 1

def snap_uf(u):
    groups = {}
    for i in range(len(u.p)):
        groups.setdefault(u.find(i), []).append(i)
    parts = sorted(groups.values(), key=lambda g: g[0])
    return "[" + "|".join(",".join(str(x) for x in g)
                           for g in parts) + "] c=%d" % u.c

def dsu_script(rng, n0, nops):
    u = UF(n0)
    ops = ["init %d" % n0]; want = ["- " + snap_uf(u)]
    for _ in range(nops):
        n = len(u.p)
        r = rng.random()
        if r < 0.45:
            a = rng.randrange(-2, n + 2); b = rng.randrange(-2, n + 2)
            ops.append("union %d %d" % (a, b))
            ret = str(u.union(a, b))
        elif r < 0.60:
            a = rng.randrange(-2, n + 2); b = rng.randrange(-2, n + 2)
            ops.append("connected %d %d" % (a, b))
            ok = 0 <= a < n and 0 <= b < n and u.find(a) == u.find(b)
            ret = "1" if ok else "0"
        elif r < 0.70:
            a = rng.randrange(-2, n + 2)
            ops.append("size %d" % a)
            ret = str(u.s[u.find(a)]) if 0 <= a < n else "-1"
        elif r < 0.78:
            a = rng.randrange(-2, n + 2)
            ops.append("find %d" % a)
            ret = "1/1" if 0 <= a < n else "0/0"
        elif r < 0.88:
            ops.append("add")
            ret = str(len(u.p))
            u.p.append(len(u.p)); u.s.append(1); u.c += 1
        elif r < 0.96:
            k = rng.randrange(-1, n + 6)
            ops.append("ensure %d" % k)
            if k < 0:
                ret = "0"
            else:
                while len(u.p) < k:
                    u.p.append(len(u.p)); u.s.append(1); u.c += 1
                ret = "1"
        else:
            ops.append("clear")
            u = UF(0); ret = "-"
        want.append("%s %s" % (ret, snap_uf(u)))
    return ops, want

for si, n0 in enumerate([0, 1, 5, 16, 16]):
    rng = random.Random(20270501 + si)
    ops, want = dsu_script(rng, n0, 200)
    run_script("dsu", ops, want, "random%d" % si)

# Kruskal hand case.
ops = ["init 5", "union 0 1", "union 1 2", "union 0 2",
       "union 2 3", "union 3 4", "union 1 4", "size 0"]
u = UF(5); want = ["- " + snap_uf(u)]
for a, b in [(0, 1), (1, 2), (0, 2), (2, 3), (3, 4), (1, 4)]:
    want.append("%d %s" % (u.union(a, b), snap_uf(u)))
want.append("5 " + snap_uf(u))
run_script("dsu", ops, want, "kruskal")

# ---- LRU: OrderedDict oracle ----
class LRU:
    def __init__(self, cap):
        self.cap = cap; self.d = OrderedDict()
        self.h = self.m = self.e = 0
    def get(self, k):
        if k in self.d:
            self.h += 1; self.d.move_to_end(k)
            return "1:%d" % self.d[k]
        self.m += 1
        return "0:0"
    def peek(self, k):
        return "1:%d" % self.d[k] if k in self.d else "0:0"
    def put(self, k, v):
        if self.cap == 0:
            return "0"
        self.d[k] = v; self.d.move_to_end(k)
        if self.cap > 0 and len(self.d) > self.cap:
            self.d.popitem(last=False); self.e += 1
        return "1"
    def snap(self):
        inner = " ".join("%s=%d" % kv for kv in self.d.items())
        return "[%s] h=%d m=%d e=%d" % (inner, self.h, self.m, self.e)

def lru_script(rng, cap, nops):
    c = LRU(cap)
    pool = ["k%d" % i for i in range(max(3, (cap if cap > 0 else 4) * 3))]
    ops = ["init %d" % cap]; want = ["- " + c.snap()]
    for _ in range(nops):
        r = rng.random(); k = rng.choice(pool)
        if r < 0.45:
            ops.append("get " + k); ret = c.get(k)
        elif r < 0.85:
            v = rng.choice([0, -1, rng.randrange(100)])
            ops.append("put %s %d" % (k, v)); ret = c.put(k, v)
        elif r < 0.90:
            ops.append("peek " + k); ret = c.peek(k)
        elif r < 0.94:
            ops.append("has " + k); ret = "1" if k in c.d else "0"
        elif r < 0.98:
            ops.append("remove " + k)
            if k in c.d:
                del c.d[k]; ret = "1"
            else:
                ret = "0"
        else:
            ops.append("clear")
            c.d.clear(); c.h = c.m = c.e = 0; ret = "-"
        want.append("%s %s" % (ret, c.snap()))
    return ops, want

for si, cap in enumerate([0, 1, 2, 3, 5, 16, -1]):
    rng = random.Random(20270601 + si)
    ops, want = lru_script(rng, cap, 300)
    run_script("lru", ops, want, "random%d" % si)

# Tombstone stress: cap 3, 2000 distinct keys.
ops = ["init 3"]; c = LRU(3); want = ["- " + c.snap()]
for i in range(2000):
    k = "key%d" % i
    ops.append("put %s %d" % (k, i)); want.append("%s %s" % (c.put(k, i), c.snap()))
    if i % 97 == 0:
        ops.append("get key0"); want.append("%s %s" % (c.get("key0"), c.snap()))
        ops.append("get " + k); want.append("%s %s" % (c.get(k), c.snap()))
run_script("lru", ops, want, "tombstone")

# ---- bitset: Python int oracle ----
def snap_bits(x):
    idx = [i for i in range(x.bit_length()) if (x >> i) & 1]
    return snap_list(idx)

def bitset_script(rng, nops):
    a = 0; b = 0
    ops = []; want = []
    bounds = [0, 1, 62, 63, 64, 65, 127, 128, 129, 199, 200, 1000]
    for _ in range(nops):
        r = rng.random()
        i = rng.choice(bounds) if rng.random() < 0.5 else rng.randrange(220)
        if r < 0.30:
            ops.append("set %d" % i); a |= 1 << i; ret = "-"
            want.append("%s %s" % (ret, snap_bits(a)))
        elif r < 0.42:
            ops.append("clear_bit %d" % i); a &= ~(1 << i)
            want.append("- " + snap_bits(a))
        elif r < 0.54:
            ops.append("flip %d" % i); a ^= 1 << i
            want.append("- " + snap_bits(a))
        elif r < 0.62:
            ops.append("test %d" % i)
            want.append("%d %s" % ((a >> i) & 1, snap_bits(a)))
        elif r < 0.72:
            ops.append("setb %d" % i); b |= 1 << i
            want.append("- %s b=%s" % (snap_bits(a), snap_bits(b)))
        elif r < 0.76:
            ops.append("clearb"); b = 0
            want.append("- %s b=%s" % (snap_bits(a), snap_bits(b)))
        elif r < 0.84:
            op = rng.choice(["and", "or", "xor", "andnot"])
            ops.append(op)
            a = {"and": a & b, "or": a | b, "xor": a ^ b,
                 "andnot": a & ~b}[op]
            want.append("- " + snap_bits(a))
        elif r < 0.88:
            n = rng.choice([0, 1, 63, 64, 65, 128, 201])
            ops.append("invert %d" % n)
            a = (a ^ ((1 << n) - 1)) & ((1 << n) - 1) if n else 0
            want.append("- " + snap_bits(a))
        elif r < 0.92:
            ops.append("count")
            want.append("%d %s" % (a.bit_count(), snap_bits(a)))
        elif r < 0.95:
            n = rng.choice([0, 1, 64, 65, 200])
            ops.append("all %d" % n)
            ok = a & ((1 << n) - 1) == (1 << n) - 1 if n else True
            want.append("%d %s" % (1 if ok else 0, snap_bits(a)))
        elif r < 0.97:
            ops.append("subset")
            want.append("%d %s" % (1 if a | b == b else 0, snap_bits(a)))
        elif r < 0.99:
            ops.append("disjoint")
            want.append("%d %s" % (1 if a & b == 0 else 0, snap_bits(a)))
        else:
            ops.append("tostr")
            want.append("%s %s" % (bin(a)[2:], snap_bits(a)))
    return ops, want

for si in range(6):
    rng = random.Random(20270701 + si)
    ops, want = bitset_script(rng, 200)
    run_script("bitset", ops, want, "random%d" % si)

# ---- traps: one process each, rc=1, stderr, empty stdout ----
TRAPS = ["deque_pop", "deque_popleft", "deque_insert_full",
         "deque_bad_maxlen", "deque_get_oob", "deque_bad_handle",
         "deque_wrong_kind", "deque_str_pop", "heap_pop",
         "heap_peek", "heap_replace", "heap_dirty_pop",
         "heap_wrong_kind", "pq_pop", "pq_dirty_push",
         "dsu_bad_new", "dsu_bad_handle", "lru_bad_cap",
         "lru_bad_handle", "bitset_neg_set", "bitset_neg_test",
         "bitset_neg_invert", "bitset_bad_handle"]
for name in TRAPS:
    total += 1
    r = subprocess.run([DRIVER, "trap", name], input=b"",
                       capture_output=True, timeout=30)
    if r.returncode != 1 or not r.stderr or r.stdout:
        fails += 1
        print("FAIL collections trap %s rc=%d out %r err %r"
              % (name, r.returncode, r.stdout, r.stderr))

print("collections differential: %d cases, %d failures" % (total, fails))
sys.exit(1 if fails else 0)
PYEOF
# std/encoding.ache is pure Ache with no main of its own; use is
# by concatenation, so the driver below is the library plus a main
# taking a mode and one argument. Byte-string inputs travel as hex
# (argv cannot carry arbitrary bytes, and Ache strings cannot hold
# NUL, so the corpus excludes NUL bytes -- the NUL-result errors
# are pinned through the decoders instead). Results print in a
# canonical form: "ok <hex>" for string results, "err <offset>
# <message>" for failures, so the python block diffs byte-exact
# against base64, bytes.hex, urllib.parse, strict UTF-8 decoding
# and a reference LEB128. Where encoding.ache is deliberately
# stricter than Python (canonical base64 trailing bits, bare %
# in percent-decoding, non-canonical varints), the expected error
# and offset are pinned in tables, not derived from Python.
cat std/encoding.ache > "$T/ache-encoding-driver.ache"
cat >> "$T/ache-encoding-driver.ache" <<'EOF'

fn show_result(r: EncResult) {
    if r.ok {
        print("ok " + enc_hex_encode(r.value))
    } else {
        print("err " + str(r.offset) + " " + r.error)
    }
}

fn show_int_result(r: EncIntResult) {
    if r.ok {
        print("ok " + str(r.value) + " " + str(r.next))
    } else {
        print("err " + str(r.offset) + " " + r.error)
    }
}

fn input_bytes(hex: string) -> string {
    let r = enc_hex_decode(hex)
    if !r.ok {
        eprint("driver input is not hex")
        exit(2)
    }
    return r.value
}

fn main() {
    let mode = arg(1)
    let a = arg(2)
    if mode == "hex-enc" {
        print(enc_hex_encode(input_bytes(a)))
    } else if mode == "hex-enc-up" {
        print(enc_hex_encode_upper(input_bytes(a)))
    } else if mode == "hex-dec" {
        show_result(enc_hex_decode(a))
    } else if mode == "b64-enc" {
        print(enc_base64_encode(input_bytes(a)))
    } else if mode == "b64url-enc" {
        print(enc_base64url_encode(input_bytes(a)))
    } else if mode == "b64url-enc-nopad" {
        print(enc_base64url_encode_nopad(input_bytes(a)))
    } else if mode == "b64-dec" {
        show_result(enc_base64_decode(a))
    } else if mode == "b64url-dec" {
        show_result(enc_base64url_decode(a))
    } else if mode == "b64url-dec-nopad" {
        show_result(enc_base64url_decode_nopad(a))
    } else if mode == "url-enc" {
        print(enc_url_encode(input_bytes(a)))
    } else if mode == "form-enc" {
        print(enc_form_encode(input_bytes(a)))
    } else if mode == "url-dec" {
        show_result(enc_url_decode(a))
    } else if mode == "form-dec" {
        show_result(enc_form_decode(a))
    } else if mode == "utf8" {
        let s = input_bytes(a)
        let c = enc_utf8_count(s)
        if c.ok {
            print("ok " + str(c.value))
        } else {
            print("err " + str(c.offset) + " " + c.error)
        }
        print(enc_utf8_error_offset(s))
        if enc_utf8_valid(s) {
            print(1)
        } else {
            print(0)
        }
    } else if mode == "utf8-enc" {
        show_result(enc_utf8_encode(parse_int(a)))
    } else if mode == "utf8-at" {
        let r = enc_utf8_decode_at(input_bytes(a), parse_int(arg(3)))
        if r.ok {
            print("ok " + str(r.codepoint) + " " + str(r.width))
        } else {
            print("err " + str(r.offset) + " " + r.error)
        }
    } else if mode == "varint-enc" {
        show_result(enc_varint_encode(parse_int(a)))
    } else if mode == "svarint-enc" {
        show_result(enc_svarint_encode(parse_int(a)))
    } else if mode == "varint-dec" {
        show_int_result(enc_varint_decode(input_bytes(a),
            parse_int(arg(3))))
    } else if mode == "svarint-dec" {
        show_int_result(enc_svarint_decode(input_bytes(a),
            parse_int(arg(3))))
    } else if mode == "zigzag-enc" {
        print(enc_zigzag_encode(parse_int(a)))
    } else if mode == "zigzag-dec" {
        print(enc_zigzag_decode(parse_int(a)))
    } else {
        eprint("unknown mode")
        exit(2)
    }
}
EOF
check_diff "$T/ache-encoding-driver.ache"
emit_diff "$T/ache-encoding-driver.ache"
"$SEED" emit-c "$T/ache-encoding-driver.ache" > "$T/ache-encoding-driver.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-encoding-driver" "$T/ache-encoding-driver.c"
command -v python3 > /dev/null 2>&1 || { echo "FAIL encoding differential needs python3"; exit 1; }
python3 - "$T/ache-encoding-driver" <<'PYEOF' || { echo "FAIL encoding differential"; exit 1; }
import base64, random, subprocess, sys
from urllib.parse import quote, quote_plus

DRIVER = sys.argv[1]
total = 0
fails = 0

def run(mode, a, extra=None):
    argv = [DRIVER, mode, a]
    if extra is not None:
        argv.append(str(extra))
    r = subprocess.run(argv, capture_output=True, timeout=30)
    return r.returncode, r.stdout.decode(), r.stderr.decode()

def check(label, got, want):
    global total, fails
    total += 1
    if got != want:
        fails += 1
        print("FAIL encoding %s want %r got %r" % (label, want, got))

def ok_hex(data):
    return "ok " + data.hex() + "\n"

# Encode/decode round trips against Python on fixed and seeded
# random inputs (no NUL bytes: Ache strings cannot hold them).
inputs = [b"", b"f", b"fo", b"foo", b"foob", b"fooba", b"foobar",
          b"hello", b"hello?", b"\xfb\xff\xfe", b"a b+c/d~e_f.g-h",
          "héllo wörld".encode(), bytes(range(1, 256)),
          b"\x01\x02\x03" * 40]
rng = random.Random(20270101)
for _ in range(60):
    n = rng.randrange(0, 65)
    inputs.append(bytes(rng.randrange(1, 256) for _ in range(n)))

for data in inputs:
    hx = data.hex()
    check("hex-enc %s" % hx[:16], run("hex-enc", hx),
          (0, data.hex() + "\n", ""))
    check("hex-enc-up %s" % hx[:16], run("hex-enc-up", hx),
          (0, data.hex().upper() + "\n", ""))
    check("hex-dec %s" % hx[:16], run("hex-dec", data.hex().upper()),
          (0, ok_hex(data), ""))
    b64 = base64.b64encode(data).decode()
    check("b64-enc %s" % hx[:16], run("b64-enc", hx), (0, b64 + "\n", ""))
    check("b64-dec %s" % hx[:16], run("b64-dec", b64),
          (0, ok_hex(data), ""))
    b64u = base64.urlsafe_b64encode(data).decode()
    check("b64url-enc %s" % hx[:16], run("b64url-enc", hx),
          (0, b64u + "\n", ""))
    check("b64url-dec %s" % hx[:16], run("b64url-dec", b64u),
          (0, ok_hex(data), ""))
    nopad = b64u.rstrip("=")
    check("b64url-enc-nopad %s" % hx[:16],
          run("b64url-enc-nopad", hx), (0, nopad + "\n", ""))
    check("b64url-dec-nopad %s" % hx[:16],
          run("b64url-dec-nopad", nopad), (0, ok_hex(data), ""))
    check("url-enc %s" % hx[:16], run("url-enc", hx),
          (0, quote(data, safe="") + "\n", ""))
    check("form-enc %s" % hx[:16], run("form-enc", hx),
          (0, quote_plus(data, safe="") + "\n", ""))
    check("url-dec %s" % hx[:16], run("url-dec", quote(data, safe="")),
          (0, ok_hex(data), ""))
    check("form-dec %s" % hx[:16],
          run("form-dec", quote_plus(data, safe="")),
          (0, ok_hex(data), ""))

# Strict-decoder errors: message and byte offset pinned.
ERRORS = [
    ("hex-dec", "abc", "err 2 odd length\n"),
    ("hex-dec", "61zz", "err 2 invalid hex character\n"),
    ("hex-dec", "6g", "err 1 invalid hex character\n"),
    ("hex-dec", "00", "err 0 result contains a NUL byte\n"),
    ("hex-dec", "6100", "err 2 result contains a NUL byte\n"),
    ("hex-dec", "0x61", "err 1 invalid hex character\n"),
    ("hex-dec", "61 6", "err 2 invalid hex character\n"),
    ("b64-dec", "aGVsbG8", "err 7 length is not a multiple of 4\n"),
    ("b64-dec", "aGVs bG8=", "err 9 length is not a multiple of 4\n"),
    ("b64-dec", "aGVsbG8*", "err 7 invalid base64 character\n"),
    ("b64-dec", "aGVsbG8-", "err 7 invalid base64 character\n"),
    ("b64url-dec", "aGVsbG8+", "err 7 invalid base64 character\n"),
    ("b64-dec", "a=GVsbG8", "err 1 misplaced padding\n"),
    ("b64-dec", "====", "err 0 misplaced padding\n"),
    ("b64-dec", "aGVsbG9=", "err 6 nonzero trailing bits\n"),
    ("b64-dec", "Zh==", "err 1 nonzero trailing bits\n"),
    ("b64-dec", "AA==", "err 0 result contains a NUL byte\n"),
    ("b64url-dec-nopad", "aGVsbG8=", "err 7 misplaced padding\n"),
    ("b64url-dec-nopad", "a", "err 0 invalid unpadded length\n"),
    ("b64url-dec-nopad", "Zh", "err 1 nonzero trailing bits\n"),
    ("url-dec", "a%", "err 1 truncated percent escape\n"),
    ("url-dec", "a%2", "err 1 truncated percent escape\n"),
    ("url-dec", "a%zz", "err 2 invalid percent escape\n"),
    ("url-dec", "a%2z", "err 3 invalid percent escape\n"),
    ("url-dec", "%00", "err 0 result contains a NUL byte\n"),
    ("form-dec", "a+%00", "err 2 result contains a NUL byte\n"),
]
for mode, a, want in ERRORS:
    check("%s %r" % (mode, a), run(mode, a), (0, want, ""))

# + is literal in url-dec and space in form-dec, and vice versa.
check("url-dec plus", run("url-dec", "a+b"), (0, ok_hex(b"a+b"), ""))
check("form-dec plus", run("form-dec", "a+b"), (0, ok_hex(b"a b"), ""))

# UTF-8: valid texts count codepoints as Python len(str) does;
# invalid byte strings report the first bad offset. The offset
# convention is the start of the malformed sequence, except a
# bad continuation byte reports its own position.
for text in ["", "hello", "héllo", "日本語", "a😀b", "Ω≈ç√",
             "é", "\x01\x7f"]:
    data = text.encode()
    want = "ok %d\n-1\n1\n" % len(text)
    check("utf8 %r" % text, run("utf8", data.hex()), (0, want, ""))
INVALID_UTF8 = [
    (b"\xc0\x80", 0),        # overlong NUL: C0 is never a start byte
    (b"\xc1\xbf", 0),        # overlong start byte
    (b"\xe0\x80\x80", 1),    # overlong 3-byte
    (b"\xed\xa0\x80", 1),    # surrogate U+D800
    (b"\xed\xbf\xbf", 1),    # surrogate U+DFFF
    (b"\xf0\x80\x80\x80", 1),  # overlong 4-byte
    (b"\xf4\x90\x80\x80", 1),  # U+110000
    (b"\xf5\x88\x98\xa0", 0),  # start byte above F4
    (b"\x80", 0),            # stray continuation
    (b"a\x80b", 1),
    (b"\xc3", 0),            # truncated
    (b"ab\xe2\x82", 2),      # truncated at end
    (b"\xe2(\xa1", 1),       # bad continuation
    (b"\xf0\x9f\x98", 0),    # truncated emoji
    (b"ok\xff", 2),
]
for data, off in INVALID_UTF8:
    rc, out, err = run("utf8", data.hex())
    lines = out.splitlines()
    check("utf8 invalid %s" % data.hex(),
          (rc, lines[1] if len(lines) > 1 else out,
           lines[2] if len(lines) > 2 else "", err),
          (0, str(off), "0", ""))
    check("utf8 invalid is err %s" % data.hex(),
          lines[0].startswith("err %d " % off), True)

for cp in [1, 65, 127, 128, 233, 2047, 2048, 8364, 65535, 65536,
           128512, 1114111]:
    check("utf8-enc %d" % cp, run("utf8-enc", str(cp)),
          (0, ok_hex(chr(cp).encode()), ""))
for cp, msg in [(0, "result contains a NUL byte"),
                (-1, "not a Unicode scalar value"),
                (55296, "not a Unicode scalar value"),
                (57343, "not a Unicode scalar value"),
                (1114112, "not a Unicode scalar value")]:
    check("utf8-enc bad %d" % cp, run("utf8-enc", str(cp)),
          (0, "err 0 %s\n" % msg, ""))
data = "aé😀b".encode()
for off, want in [(0, "ok 97 1\n"), (1, "ok 233 2\n"),
                  (3, "ok 128512 4\n"), (7, "ok 98 1\n"),
                  (2, None), (8, None), (-1, None)]:
    rc, out, err = run("utf8-at", data.hex(), off)
    if want is not None:
        check("utf8-at %d" % off, (rc, out, err), (0, want, ""))
    else:
        check("utf8-at bad %d" % off, out.startswith("err "), True)

# LEB128 varints and zigzag against a reference implementation.
def ref_varint(v):
    out = bytearray()
    x = v & (1 << 64) - 1
    while True:
        b = x & 127
        x >>= 7
        if x:
            out.append(b | 128)
        else:
            out.append(b)
            return bytes(out)

def ref_zigzag(n):
    return (n << 1) ^ (n >> 63)

VALUES = [1, 2, 63, 127, 128, 300, 16383, 16384, 2097151,
          2**28, 2**35 + 7, 2**56, 2**63 - 1, -1, -2, -300,
          -(2**63), 1234567890123456789]
for v in VALUES:
    enc = ref_varint(v)
    check("varint-enc %d" % v, run("varint-enc", str(v)),
          (0, ok_hex(enc), ""))
    check("varint-dec %d" % v, run("varint-dec", enc.hex(), 0),
          (0, "ok %d %d\n" % (v, len(enc)), ""))
    # Reading from a stream offset skips a prefix byte.
    check("varint-dec offset %d" % v,
          run("varint-dec", (b"\x2a" + enc).hex(), 1),
          (0, "ok %d %d\n" % (v, 1 + len(enc)), ""))
check("varint-enc 0", run("varint-enc", "0"),
      (0, "err 0 result contains a NUL byte\n", ""))
for hx, off, want in [
        ("80", 0, "err 0 truncated varint\n"),
        ("8080", 0, "err 0 truncated varint\n"),
        # Non-canonical forms end in a 0x00 byte, which no Ache
        # string can hold, so that decoder check is defensive
        # only and cannot be reached through this driver.
        ("ffffffffffffffffff7f", 0,
         "err 9 varint overflows 64 bits\n"),
        ("ffffffffffffffffff01", 0, None),  # -1, ten bytes, ok
        ("8080808080808080808001", 0, "err 9 varint is too long\n"),
        ("2a", 5, "err 5 offset out of range\n"),
        ("2a", -1, "err -1 offset out of range\n")]:
    rc, out, err = run("varint-dec", hx, off)
    if want is not None:
        check("varint-dec bad %s" % hx, (rc, out, err), (0, want, ""))
    else:
        check("varint-dec max", (rc, out, err), (0, "ok -1 10\n", ""))

for n in [0, -1, 1, -2, 2, -64, 64, 2**62, -(2**63), 2**63 - 1]:
    z = ref_zigzag(n)
    signed_z = z - (1 << 64) if z >= 1 << 63 else z
    check("zigzag-enc %d" % n, run("zigzag-enc", str(n)),
          (0, str(signed_z) + "\n", ""))
    check("zigzag-dec %d" % n, run("zigzag-dec", str(signed_z)),
          (0, str(n) + "\n", ""))
    if n != 0:
        enc = ref_varint(signed_z)
        check("svarint-enc %d" % n, run("svarint-enc", str(n)),
              (0, ok_hex(enc), ""))
        check("svarint-dec %d" % n, run("svarint-dec", enc.hex(), 0),
              (0, "ok %d %d\n" % (n, len(enc)), ""))
check("svarint-enc 0", run("svarint-enc", "0"),
      (0, "err 0 result contains a NUL byte\n", ""))

print("encoding differential: %d cases, %d failures" % (total, fails))
sys.exit(1 if fails else 0)
PYEOF
# std/math.ache is pure Ache with no main of its own; use is by
# concatenation, so the driver below is the library plus a main
# taking a mode and one or two float arguments, printing the
# result with str_float (exact round-trip) so the python block
# can diff numerically against Python's math module. Semantics
# are IEEE/C style where Python raises: the oracle translates
# ValueError/OverflowError into the documented nan/inf values,
# and the pinned special cases (log(0) = -inf, gamma poles,
# pow NaN exceptions, atan2 signed zeros, hypot(inf, nan) = inf)
# are asserted explicitly. Transcendentals are compared at
# 1e-12 relative (sin/cos/erf also pass on absolute error, since
# they cross zero); measured worst cases are far tighter.
cat std/math.ache > "$T/ache-math-driver.ache"
cat >> "$T/ache-math-driver.ache" <<'EOF'

fn show(v: float) {
    print(str_float(v))
}

fn main() {
    let mode = arg(1)
    let x = parse_float(arg(2))
    let mut y = 0.0
    if arg_count() > 3 {
        y = parse_float(arg(3))
    }
    if mode == "exp" { show(math_exp(x)) }
    else if mode == "expm1" { show(math_expm1(x)) }
    else if mode == "log" { show(math_log(x)) }
    else if mode == "log2" { show(math_log2(x)) }
    else if mode == "log10" { show(math_log10(x)) }
    else if mode == "log1p" { show(math_log1p(x)) }
    else if mode == "pow" { show(math_pow(x, y)) }
    else if mode == "cbrt" { show(math_cbrt(x)) }
    else if mode == "hypot" { show(math_hypot(x, y)) }
    else if mode == "sin" { show(math_sin(x)) }
    else if mode == "cos" { show(math_cos(x)) }
    else if mode == "tan" { show(math_tan(x)) }
    else if mode == "asin" { show(math_asin(x)) }
    else if mode == "acos" { show(math_acos(x)) }
    else if mode == "atan" { show(math_atan(x)) }
    else if mode == "atan2" { show(math_atan2(x, y)) }
    else if mode == "sinh" { show(math_sinh(x)) }
    else if mode == "cosh" { show(math_cosh(x)) }
    else if mode == "tanh" { show(math_tanh(x)) }
    else if mode == "asinh" { show(math_asinh(x)) }
    else if mode == "acosh" { show(math_acosh(x)) }
    else if mode == "atanh" { show(math_atanh(x)) }
    else if mode == "gamma" { show(math_gamma(x)) }
    else if mode == "lgamma" { show(math_lgamma(x)) }
    else if mode == "erf" { show(math_erf(x)) }
    else if mode == "erfc" { show(math_erfc(x)) }
    else if mode == "fmod" { show(math_fmod(x, y)) }
    else if mode == "remainder" { show(math_remainder(x, y)) }
    else if mode == "trunc" { show(math_trunc(x)) }
    else if mode == "round" { show(math_round(x)) }
    else if mode == "copysign" { show(math_copysign(x, y)) }
    else if mode == "factorial" { show(math_factorial(parse_int(arg(2)))) }
    else { eprint("unknown mode") exit(2) }
}
EOF
check_diff "$T/ache-math-driver.ache"
emit_diff "$T/ache-math-driver.ache"
"$SEED" emit-c "$T/ache-math-driver.ache" > "$T/ache-math-driver.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-math-driver" "$T/ache-math-driver.c"
command -v python3 > /dev/null 2>&1 || { echo "FAIL math differential needs python3"; exit 1; }
python3 - "$T/ache-math-driver" <<'PYEOF' || { echo "FAIL math differential"; exit 1; }
import math, random, subprocess, sys

DRIVER = sys.argv[1]
random.seed(42)
total = 0
fails = 0

def run(mode, *args):
    argv = [DRIVER, mode] + [repr(a) for a in args]
    r = subprocess.run(argv, capture_output=True, text=True, timeout=30)
    if r.returncode != 0:
        return None
    return float(r.stdout.strip())

def check(mode, args, want, tol=2e-12):
    global total, fails
    total += 1
    got = run(mode, *args)
    if got is None:
        fails += 1
        print("FAIL math %s %r: driver failed" % (mode, args))
        return
    if math.isnan(want):
        ok = math.isnan(got)
    elif math.isinf(want):
        ok = got == want
    elif want == 0:
        ok = got == 0 and math.copysign(1, got) == math.copysign(1, want)
    else:
        ok = (abs(got - want) <= tol * abs(want)
              or abs(got - want) <= 1e-12)
    if not ok:
        fails += 1
        print("FAIL math %s %r want %r got %r" % (mode, args, want, got))

def py(f, *a):
    try:
        return f(*a)
    except ValueError:
        return math.nan
    except OverflowError:
        return math.inf

unary = {
 "exp": (math.exp, [random.uniform(-745, 709) for _ in range(60)]
         + [0, -0.0, 1, -1, 709.782712893384, 710,
            -745.1332191019411, -746, math.inf, -math.inf, math.nan]),
 "expm1": (math.expm1, [random.uniform(-10, 10) for _ in range(40)]
           + [0, -0.0, 1e-16, -1e-16, 710, -100]),
 "log": (math.log, [10 ** random.uniform(-308, 308) for _ in range(60)]
         + [1, 5e-324, math.inf, math.nan]),
 "log2": (math.log2, [10 ** random.uniform(-300, 300) for _ in range(30)]
          + [8, 0.5, 5e-324]),
 "log10": (math.log10, [10 ** random.uniform(-300, 300) for _ in range(30)]
           + [1000, 0.001]),
 "log1p": (math.log1p, [random.uniform(-0.99, 10) for _ in range(40)]
           + [0, -0.0, 1e-16]),
 "cbrt": (math.cbrt, [random.uniform(-1e6, 1e6) for _ in range(40)]
          + [-8, 27, 0, -0.0, 1e308, -1e308]),
 "sin": (math.sin, [random.uniform(-1e6, 1e6) for _ in range(60)]
         + [0, -0.0, math.pi, math.pi / 2, math.inf, math.nan]),
 "cos": (math.cos, [random.uniform(-1e6, 1e6) for _ in range(60)]
         + [0, math.pi, math.pi / 2]),
 "tan": (math.tan, [random.uniform(-100, 100) for _ in range(60)]
         + [0, -0.0, 1, math.pi / 4]),
 "asin": (math.asin, [random.uniform(-1, 1) for _ in range(40)]
          + [1, -1, 2, 0, -0.0]),
 "acos": (math.acos, [random.uniform(-1, 1) for _ in range(40)]
          + [1, -1, 0]),
 "atan": (math.atan, [random.uniform(-1e6, 1e6) for _ in range(40)]
          + [0, -0.0, 1, math.inf, -math.inf]),
 "sinh": (math.sinh, [random.uniform(-710, 710) for _ in range(40)]
          + [0, -0.0, 710.4758600739439, 711]),
 "cosh": (math.cosh, [random.uniform(-710, 710) for _ in range(40)]
          + [0, 711]),
 "tanh": (math.tanh, [random.uniform(-30, 30) for _ in range(40)]
          + [0, -0.0, 1e308, -1e308]),
 "asinh": (math.asinh, [random.uniform(-1e6, 1e6) for _ in range(30)]
           + [0, -0.0, 1e308, -1e308]),
 "acosh": (math.acosh, [1 + random.uniform(0, 1e6) for _ in range(30)]
           + [1, 0.5, 1e308]),
 "atanh": (math.atanh, [random.uniform(-0.999, 0.999) for _ in range(30)]
           + [0, -0.0, 2]),
 "gamma": (math.gamma, [random.uniform(-30, 171) for _ in range(60)]
           + [0.5, 5, 1, 2, -0.5, 171, 172, math.inf]),
 "lgamma": (math.lgamma, [random.uniform(-30, 1000) for _ in range(40)]
            + [0.5, 5, -0.5, 172, 1e308]),
 "erf": (math.erf, [random.uniform(-6, 6) for _ in range(40)]
         + [0, -0.0, 1, math.inf, -math.inf]),
 "erfc": (math.erfc, [random.uniform(-6, 10) for _ in range(40)]
          + [0, 1, 3, 10, 27]),
 "trunc": (lambda v: math.copysign(math.floor(abs(v)), v),
           [1.9, -1.9, 0.5, -0.5, 1e308]),
}
for mode, (f, xs) in unary.items():
    for x in xs:
        if mode in ("gamma", "lgamma") and math.isfinite(x) \
                and abs(x - round(x)) < 0.05:
            continue
        check(mode, (x,), py(f, x))

# IEEE-style domain results, pinned where Python raises.
check("log", (0.0,), -math.inf)
check("log", (-0.0,), -math.inf)
check("log", (-1.0,), math.nan)
check("log1p", (-1.0,), -math.inf)
check("atanh", (1.0,), math.inf)
check("atanh", (-1.0,), -math.inf)
check("gamma", (0.0,), math.inf)
check("gamma", (-0.0,), -math.inf)
check("gamma", (-1.0,), math.nan)

for a, b in [(2, 10), (-8, 3), (-8, 1 / 3), (0, 0), (0, -1),
             (1, math.nan), (math.nan, 0), (10, 308), (10, 309),
             (0.5, 1074), (0.5, 1075), (-0.0, 3), (-0.0, 2),
             (1.5, 2.5), (0.9999999999999999, 1e16), (2, -3),
             (1e308, 2), (-2, 0.5), (5, 0), (math.inf, -1),
             (-math.inf, 3), (-math.inf, 2.5)]:
    if a == 0 and b < 0:
        want = math.inf
    elif a < 0 and math.isfinite(a) and b != math.floor(b):
        want = math.nan
    else:
        want = py(math.pow, a, b)
    check("pow", (a, b), want)
for a, b in [(3, 4), (3e200, 4e200), (3e-200, 4e-200),
             (math.inf, math.nan), (0, 0), (5e-324, 5e-324)]:
    check("hypot", (a, b), math.hypot(a, b))
for a, b in [(1, 1), (1, -1), (-1, -1), (0, 0), (-0.0, 0), (0, -0.0),
             (-0.0, -0.0), (math.inf, math.inf), (math.inf, -math.inf),
             (1, 0), (-1, 0)]:
    check("atan2", (a, b), math.atan2(a, b))
for a, b in [(-5, 3), (5, -3), (5.5, 2), (math.inf, 2), (1, 0),
             (1e308, 3), (1e308, 7), (5e-324, 2)]:
    check("fmod", (a, b), py(math.fmod, a, b))
for a, b in [(3, 2), (5, 2), (7, 2), (-3, 2), (1e308, 3),
             (math.inf, 2), (1, 0)]:
    check("remainder", (a, b), py(math.remainder, a, b))
# Payne-Hanek path: trig stays accurate at huge arguments.
for mode, f in [("sin", math.sin), ("cos", math.cos),
                ("tan", math.tan)]:
    for x in [1e16, 1e22, 1e100, 1e308, -1e308, 16777217.0]:
        check(mode, (x,), f(x))
for n in [0, 1, 5, 20, 170, 171, -1]:
    if n < 0:
        want = math.nan
    elif n <= 170:
        want = float(math.factorial(n))
    else:
        want = math.inf
    check("factorial", (n,), want)
# math_round is half away from zero, not Python's banker's rule.
for x, want in [(2.5, 3.0), (-2.5, -3.0), (2.4, 2.0), (-2.4, -2.0)]:
    check("round", (x,), want)

print("math differential: %d cases, %d failures" % (total, fails))
sys.exit(1 if fails else 0)
PYEOF
echo "PASS math differential"
# std/fs.ache is pure Ache with no main of its own; use is by
# concatenation, so the driver below is fs.ache plus a main that
# dispatches on argv. The python3 block builds fixture trees
# under $T, diffs driver output and the resulting on-disk state
# against os/shutil/fnmatch, and pins the divergences explicitly:
# listings are newline-joined strings (arrays cannot be
# returned), a broken symlink is "missing", walk follows
# symlinked directories and is stopped only by its depth cap,
# and there is no recursive delete to test because the module
# deliberately does not offer one.
cat std/fs.ache > "$T/ache-fs-driver.ache"
cat >> "$T/ache-fs-driver.ache" <<'EOF'

fn bool_int(b: bool) -> int {
    if b {
        return 1
    }
    return 0
}

fn show(s: string) -> string {
    return "[" + s + "]"
}

fn main() -> int {
    let mode = arg(1)
    if mode == "kind" {
        print(fs_kind(arg(2)))
        return 0
    }
    if mode == "read_or" {
        print(show(fs_read_or(arg(2), arg(3))))
        return 0
    }
    if mode == "write_lines" {
        print(bool_int(fs_write_lines(arg(2), arg(3))))
        return 0
    }
    if mode == "append_line" {
        print(bool_int(fs_append_line(arg(2), arg(3))))
        return 0
    }
    if mode == "count_lines" {
        print(fs_count_lines(arg(2)))
        return 0
    }
    if mode == "touch" {
        print(bool_int(fs_touch(arg(2))))
        return 0
    }
    if mode == "ensure_dir" {
        print(bool_int(fs_ensure_dir(arg(2))))
        return 0
    }
    if mode == "ensure_parent" {
        print(bool_int(fs_ensure_parent(arg(2))))
        return 0
    }
    if mode == "write_mkdirs" {
        print(bool_int(fs_write_mkdirs(arg(2), arg(3))))
        return 0
    }
    if mode == "write_atomic" {
        print(bool_int(fs_write_atomic(arg(2), arg(3))))
        return 0
    }
    if mode == "copy" {
        print(bool_int(fs_copy_text(arg(2), arg(3))))
        return 0
    }
    if mode == "move" {
        print(bool_int(fs_move(arg(2), arg(3))))
        return 0
    }
    if mode == "list" {
        print(show(fs_list(arg(2))))
        return 0
    }
    if mode == "list_files" {
        print(show(fs_list_files(arg(2), arg(3))))
        return 0
    }
    if mode == "walk" {
        print(show(fs_walk(arg(2), parse_int(arg(3)))))
        return 0
    }
    if mode == "find_ext" {
        print(show(fs_find_ext(arg(2), arg(3),
                               parse_int(arg(4)))))
        return 0
    }
    if mode == "dir_size" {
        print(fs_dir_size(arg(2), parse_int(arg(3))))
        return 0
    }
    if mode == "empty_dir" {
        print(bool_int(fs_is_empty_dir(arg(2))))
        return 0
    }
    if mode == "glob_match" {
        print(bool_int(fs_glob_match(arg(2), arg(3))))
        return 0
    }
    if mode == "glob" {
        print(show(fs_glob(arg(2), arg(3))))
        return 0
    }
    if mode == "join_under" {
        print(show(fs_join_under(arg(2), arg(3))))
        return 0
    }
    if mode == "expand_user" {
        print(show(fs_expand_user(arg(2))))
        return 0
    }
    if mode == "env_or" {
        print(show(fs_env_or(arg(2), arg(3))))
        return 0
    }
    if mode == "env_nonempty" {
        print(show(fs_env_nonempty_or(arg(2), arg(3))))
        return 0
    }
    if mode == "env_int" {
        print(fs_env_int_or(arg(2), parse_int(arg(3))))
        return 0
    }
    if mode == "env_bool" {
        print(bool_int(fs_env_bool_or(arg(2),
                                      parse_int(arg(3)) == 1)))
        return 0
    }
    if mode == "home" {
        print(show(fs_home()))
        return 0
    }
    if mode == "temp_dir" {
        print(show(fs_temp_dir()))
        return 0
    }
    if mode == "program_name" {
        print(show(fs_program_name()))
        return 0
    }
    if mode == "arg_or" {
        print(show(fs_arg_or(parse_int(arg(2)), arg(3))))
        return 0
    }
    return 2
}
EOF
check_diff "$T/ache-fs-driver.ache"
emit_diff "$T/ache-fs-driver.ache"
"$SEED" emit-c "$T/ache-fs-driver.ache" > "$T/ache-fs-driver.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-fs-driver" "$T/ache-fs-driver.c"
command -v python3 > /dev/null 2>&1 || { echo "FAIL fs differential needs python3"; exit 1; }
python3 - "$T/ache-fs-driver" "$T/ache-fs-root" <<'PYEOF' || { echo "FAIL fs differential"; exit 1; }
import fnmatch, os, shutil, subprocess, sys
DRIVER, ROOT = sys.argv[1], sys.argv[2]
fails = 0
total = 0

def run(argv, env=None):
    e = dict(os.environ)
    if env:
        for k, v in env.items():
            if v is None:
                e.pop(k, None)
            else:
                e[k] = v
    return subprocess.run([DRIVER] + argv, capture_output=True,
                          timeout=30, env=e)

def check(name, argv, want, env=None):
    global fails, total
    total += 1
    r = run(argv, env)
    got = r.stdout.decode()
    if r.returncode != 0 or r.stderr or got != want + "\n":
        fails += 1
        print("FAIL fs %s %r rc=%d got %r err %r want %r"
              % (name, argv, r.returncode, got, r.stderr, want))

def bracket(s):
    return "[" + s + "]"

def join_lines(paths):
    return bracket("\n".join(paths))

# Fixture tree, mirrored expectations computed with os below.
tree = os.path.join(ROOT, "tree")
os.makedirs(os.path.join(tree, "sub", "deep"))
os.makedirs(os.path.join(tree, "empty_dir"))
files = {
    "a.txt": "hello\n", "b.md": "# title\n", ".hidden": "h",
    os.path.join("sub", "c.txt"): "see\n",
    os.path.join("sub", "d.log"): "log\nlog\n",
    os.path.join("sub", "deep", "e.txt"): "deep\n",
}
for rel, text in files.items():
    with open(os.path.join(tree, rel), "w") as f:
        f.write(text)
os.symlink("a.txt", os.path.join(tree, "link_file"))
os.symlink("sub", os.path.join(tree, "link_dir"))
os.symlink("nope", os.path.join(tree, "broken"))
os.mkfifo(os.path.join(tree, "pipe"))

# fs_kind against os.path probes.
for rel, want in [("a.txt", "file"), ("sub", "dir"),
                  ("pipe", "other"), ("broken", "missing"),
                  ("nope", "missing"), ("link_file", "file"),
                  ("link_dir", "dir"), ("", "missing")]:
    p = os.path.join(tree, rel) if rel else ""
    check("kind", ["kind", p], want)
check("kind", ["kind", "/"], "dir")

# read_or: present, empty, missing, directory, fifo (must not
# block: the fifo is not a regular file, so the fallback wins).
check("read_or", ["read_or", os.path.join(tree, "a.txt"), "FB"],
      bracket("hello\n"))
check("read_or", ["read_or", os.path.join(tree, ".hidden"), "FB"],
      bracket("h"))
check("read_or", ["read_or", os.path.join(tree, "nope"), "FB"],
      bracket("FB"))
check("read_or", ["read_or", os.path.join(tree, "sub"), "FB"],
      bracket("FB"))
check("read_or", ["read_or", os.path.join(tree, "pipe"), "FB"],
      bracket("FB"))

# count_lines against a Python model.
for text in ["", "a", "a\n", "a\nb", "a\nb\n", "\n", "\n\n",
             "a\r\nb\r\n"]:
    want = 0 if text == "" else text.count("\n") + \
        (0 if text.endswith("\n") else 1)
    check("count_lines", ["count_lines", text], str(want))

# Mutations on a scratch subtree, state verified with os.
work = os.path.join(ROOT, "work")
os.makedirs(work)
deep = os.path.join(work, "x", "y", "z")
check("ensure_dir", ["ensure_dir", deep], "1")
check("ensure_dir", ["ensure_dir", deep], "1")
total += 1
if not os.path.isdir(deep):
    fails += 1
    print("FAIL fs ensure_dir state")
blocker = os.path.join(work, "blocker")
with open(blocker, "w") as f:
    f.write("x")
check("ensure_dir", ["ensure_dir", os.path.join(blocker, "sub")],
      "0")
check("ensure_dir", ["ensure_dir", blocker], "0")
check("ensure_dir", ["ensure_dir", ""], "0")
check("ensure_dir", ["ensure_dir", "/"], "1")
check("ensure_parent", ["ensure_parent", "bare.txt"], "1")
nested = os.path.join(work, "p", "q", "f.txt")
check("write_mkdirs", ["write_mkdirs", nested, "data"], "1")
total += 1
if open(nested).read() != "data":
    fails += 1
    print("FAIL fs write_mkdirs state")
check("write_lines", ["write_lines", nested, "one\ntwo"], "1")
total += 1
if open(nested).read() != "one\ntwo\n":
    fails += 1
    print("FAIL fs write_lines newline")
check("write_lines", ["write_lines", nested, ""], "1")
total += 1
if open(nested).read() != "":
    fails += 1
    print("FAIL fs write_lines empty")
check("append_line", ["append_line", nested, "three"], "1")
total += 1
if open(nested).read() != "three\n":
    fails += 1
    print("FAIL fs append_line state")
touched = os.path.join(work, "touched.txt")
check("touch", ["touch", touched], "1")
check("touch", ["touch", touched], "1")
check("touch", ["touch", work], "0")
atomic = os.path.join(work, "atomic.txt")
check("write_atomic", ["write_atomic", atomic, "v1"], "1")
check("write_atomic", ["write_atomic", atomic, "v2"], "1")
total += 1
leftovers = [n for n in os.listdir(work) if ".tmp" in n]
if open(atomic).read() != "v2" or leftovers:
    fails += 1
    print("FAIL fs write_atomic state %r" % leftovers)
check("write_atomic",
      ["write_atomic", os.path.join(work, "no", "f.txt"), "v"],
      "0")
copied = os.path.join(work, "copied.txt")
check("copy", ["copy", atomic, copied], "1")
check("copy", ["copy", atomic, atomic], "1")
check("copy", ["copy", os.path.join(work, "nope"), copied], "0")
check("copy", ["copy", work, copied], "0")
total += 1
if open(copied).read() != "v2":
    fails += 1
    print("FAIL fs copy state")
moved = os.path.join(work, "moved.txt")
check("move", ["move", copied, moved], "1")
total += 1
if os.path.exists(copied) or open(moved).read() != "v2":
    fails += 1
    print("FAIL fs move state")
check("move", ["move", work, moved], "0")
check("move", ["move", os.path.join(work, "nope"), moved], "0")

# Listing, walking, sizing against os models. The walk model
# follows symlinked directories exactly as the module does and
# stops at the same depth cap.
def walk_model(root, max_depth):
    out = []
    def into(d, left):
        for name in sorted(os.listdir(d)):
            full = os.path.join(d, name)
            out.append(full)
            if left > 1 and os.path.isdir(full):
                into(full, left - 1)
    if max_depth > 0 and os.path.isdir(root):
        into(root, max_depth)
    return out

check("list", ["list", tree],
      join_lines(sorted(os.listdir(tree))))
check("list", ["list", os.path.join(tree, "empty_dir")], "[]")
check("list", ["list", os.path.join(tree, "a.txt")], "[]")
check("list", ["list", os.path.join(tree, "nope")], "[]")
for ext in ["txt", ".txt", "md", "", "log", "TXT"]:
    want_ext = ext if ext.startswith(".") or ext == "" \
        else "." + ext
    want = [os.path.join(tree, n) for n in sorted(os.listdir(tree))
            if os.path.isfile(os.path.join(tree, n))
            and (want_ext == ""
                 or os.path.splitext(n)[1] == want_ext
                 and not (n.startswith(".")
                          and n.count(".") == 1))]
    # path_ext gives dotfiles no extension; splitext agrees
    # except for names like ".hidden", handled above.
    check("list_files", ["list_files", tree, ext],
          join_lines(want))
for depth in [0, 1, 2, 3, 9]:
    check("walk", ["walk", tree, str(depth)],
          join_lines(walk_model(tree, depth)))
check("walk", ["walk", os.path.join(tree, "a.txt"), "3"], "[]")
for ext, depth in [("txt", 9), ("log", 2), ("", 1)]:
    want_ext = "." + ext if ext else ""
    want = [p for p in walk_model(tree, depth)
            if os.path.isfile(p)
            and (want_ext == ""
                 or os.path.splitext(os.path.basename(p))[1]
                 == want_ext)]
    check("find_ext", ["find_ext", tree, ext, str(depth)],
          join_lines(want))
for depth in [0, 1, 2, 9]:
    want = sum(os.path.getsize(p) for p in walk_model(tree, depth)
               if os.path.isfile(p)) if depth else 0
    check("dir_size", ["dir_size", tree, str(depth)], str(want))
check("dir_size", ["dir_size", os.path.join(tree, "a.txt"), "3"],
      "-1")
check("empty_dir", ["empty_dir", os.path.join(tree, "empty_dir")],
      "1")
check("empty_dir", ["empty_dir", tree], "0")
check("empty_dir", ["empty_dir", os.path.join(tree, "a.txt")], "0")

# Glob matching against fnmatch, minus its character classes,
# which the module deliberately treats as literal bytes.
for pat, name in [("*.txt", "a.txt"), ("*.txt", ".hidden.txt"),
                  ("*", ".hidden"), ("a?c", "abc"), ("a?c", "ac"),
                  ("a*c", "abbbc"), ("a*c", "ab"), ("", ""),
                  ("*", ""), ("?", ""), ("a*b*c", "aXbYc"),
                  ("a*b*c", "acb"), ("*.tar.gz", "x.tar.gz"),
                  ("exact", "exact"), ("exact", "exact2")]:
    want = "1" if fnmatch.fnmatchcase(name, pat) else "0"
    check("glob_match", ["glob_match", pat, name], want)
check("glob_match", ["glob_match", "[a]", "[a]"], "1")
check("glob_match", ["glob_match", "[a]", "a"], "0")
for pat in ["*.txt", "s*", "*", "?.md"]:
    want = [os.path.join(tree, n) for n in sorted(os.listdir(tree))
            if fnmatch.fnmatchcase(n, pat)]
    check("glob", ["glob", tree, pat], join_lines(want))

# join_under: lexical containment, escapes are "".
for root, rel, want in [
        ("a/b", "c", "a/b/c"), ("a/b", "c/../d", "a/b/d"),
        ("a/b", "../c", ""), ("a", "..", ""), ("a", "../a", "a"),
        ("a", "/etc", ""), ("a", "", "a"), ("", "b", ""),
        (".", "b", "b"), (".", "../b", ""), (".", "a/../b", "b"),
        ("/", "etc/passwd", "/etc/passwd"), ("/a", "../b", ""),
        ("a", "b/../../c", ""), ("../a", "b", "../a/b"),
        ("a//b/", "./c", "a/b/c")]:
    check("join_under", ["join_under", root, rel], bracket(want))

# Environment and process helpers, env controlled per case.
check("env_or", ["env_or", "FS_TEST_VAR", "dflt"], "[dflt]",
      {"FS_TEST_VAR": None})
check("env_or", ["env_or", "FS_TEST_VAR", "dflt"], "[]",
      {"FS_TEST_VAR": ""})
check("env_or", ["env_or", "FS_TEST_VAR", "dflt"], "[set]",
      {"FS_TEST_VAR": "set"})
check("env_nonempty", ["env_nonempty", "FS_TEST_VAR", "dflt"],
      "[dflt]", {"FS_TEST_VAR": ""})
for value, want in [("42", "42"), (" -7 ", "-7"), ("+3", "3"),
                    ("0", "0"), ("4x", "9"), ("", "9"),
                    ("-", "9"), ("9223372036854775807",
                    "9223372036854775807"),
                    ("9223372036854775808", "9"),
                    ("-9223372036854775808",
                    "-9223372036854775808"),
                    ("-9223372036854775809", "9"),
                    ("99999999999999999999", "9")]:
    check("env_int", ["env_int", "FS_TEST_VAR", "9"], want,
          {"FS_TEST_VAR": value})
check("env_int", ["env_int", "FS_TEST_VAR", "9"], "9",
      {"FS_TEST_VAR": None})
for value, fb, want in [("1", "0", "1"), ("TRUE", "0", "1"),
                        ("yes", "0", "1"), ("On", "0", "1"),
                        ("0", "1", "0"), ("false", "1", "0"),
                        ("NO", "1", "0"), ("off", "1", "0"),
                        ("maybe", "1", "1"), ("maybe", "0", "0"),
                        ("", "1", "1")]:
    check("env_bool", ["env_bool", "FS_TEST_VAR", fb], want,
          {"FS_TEST_VAR": value})
check("home", ["home"], "[/home/tester]", {"HOME": "/home/tester"})
check("home", ["home"], "[]", {"HOME": None})
check("temp_dir", ["temp_dir"], "[/var/tmp]",
      {"TMPDIR": "/var/tmp"})
check("temp_dir", ["temp_dir"], "[/tmp]", {"TMPDIR": None})
check("temp_dir", ["temp_dir"], "[/tmp]", {"TMPDIR": ""})
for path, want in [("~", "/home/tester"),
                   ("~/x/y", "/home/tester/x/y"),
                   ("~//x", "/home/tester/x"),
                   ("~other/x", "~other/x"), ("a/~", "a/~"),
                   ("/abs", "/abs")]:
    check("expand_user", ["expand_user", path], bracket(want),
          {"HOME": "/home/tester"})
check("expand_user", ["expand_user", "~/x"], "[~/x]",
      {"HOME": None})
check("program_name", ["program_name"],
      bracket(os.path.basename(DRIVER)))
check("arg_or", ["arg_or", "0", "none"], "[arg_or]")
check("arg_or", ["arg_or", "2", "none"], "[none]")
check("arg_or", ["arg_or", "-1", "none"], "[none]")

# Programmer-error traps: negative depth exits 1 with stderr.
for argv in [["walk", tree, "-1"], ["find_ext", tree, "txt", "-1"],
             ["dir_size", tree, "-1"]]:
    total += 1
    r = run(argv)
    if r.returncode != 1 or not r.stderr or r.stdout:
        fails += 1
        print("FAIL fs trap %r rc=%d err %r"
              % (argv, r.returncode, r.stderr))

print("fs differential: %d cases, %d failures" % (total, fails))
sys.exit(1 if fails else 0)
PYEOF
echo "PASS fs differential"
# std/url.ache is pure Ache with no main of its own; use is by
# concatenation, so the driver below is url.ache plus a main that
# dispatches on argv. The python3 block diffs splitting, joining,
# netloc accessors, quoting and query handling against
# urllib.parse, and pins the deliberate divergences explicitly:
# strict percent-decoding (a bare % is an error, %00 is an error),
# query blanks kept, an invalid port as -2 instead of a raise,
# and the NFKC netloc deny table in place of normalization.
cat std/url.ache > "$T/ache-url-driver.ache"
cat >> "$T/ache-url-driver.ache" <<'EOF'

fn bool_int(b: bool) -> int {
    if b {
        return 1
    }
    return 0
}

fn show(s: string) -> string {
    return "[" + s + "]"
}

fn hex_of(s: string) -> string {
    let mut parts = split("", ",")
    let mut i = 0
    while i < len(s) {
        let b = byte_at(s, i)
        push(parts, slice("0123456789abcdef", b >> 4, (b >> 4) + 1) +
            slice("0123456789abcdef", b & 15, (b & 15) + 1))
        i += 1
    }
    return join(parts, "")
}

fn main() -> int {
    let mode = arg(1)
    if mode == "split" {
        let p = url_split(arg(2))
        if !p.ok {
            print("err " + p.error)
            return 0
        }
        print("ok")
        print(show(p.scheme))
        print(show(p.netloc))
        print(show(p.path))
        print(show(p.query))
        print(show(p.fragment))
        print(show(url_unsplit(p)))
        return 0
    }
    if mode == "split_with" {
        let p = url_split_with(arg(2), arg(3),
            parse_int(arg(4)) == 1)
        if !p.ok {
            print("err " + p.error)
            return 0
        }
        print("ok")
        print(show(p.scheme))
        print(show(p.netloc))
        print(show(p.path))
        print(show(p.query))
        print(show(p.fragment))
        print(show(url_unsplit(p)))
        return 0
    }
    if mode == "join" {
        print(show(url_join(arg(2), arg(3))))
        return 0
    }
    if mode == "netloc" {
        let n = arg(2)
        print(show(url_username(n)))
        print(show(url_password(n)))
        print(bool_int(url_has_userinfo(n)))
        print(bool_int(url_has_password(n)))
        print(show(url_hostname(n)))
        print(url_port(n))
        return 0
    }
    if mode == "quote" {
        print(show(url_quote(arg(2), arg(3))))
        return 0
    }
    if mode == "quote_plus" {
        print(show(url_quote_plus(arg(2), arg(3))))
        return 0
    }
    if mode == "unquote" {
        let r = url_unquote(arg(2))
        if r.ok {
            print("ok " + hex_of(r.value))
        } else {
            print("err " + str(r.offset) + " " + r.error)
        }
        return 0
    }
    if mode == "unquote_plus" {
        let r = url_unquote_plus(arg(2))
        if r.ok {
            print("ok " + hex_of(r.value))
        } else {
            print("err " + str(r.offset) + " " + r.error)
        }
        return 0
    }
    if mode == "query" {
        let q = arg(2)
        print(url_query_count(q))
        let mut i = 0
        while i < url_query_count(q) {
            print(hex_of(url_query_key_at(q, i)) + "=" +
                hex_of(url_query_value_at(q, i)))
            i += 1
        }
        return 0
    }
    if mode == "query_get" {
        let r = url_query_get(arg(2), arg(3))
        print(bool_int(r.found))
        print(hex_of(r.value))
        return 0
    }
    if mode == "query_append" {
        print(show(url_query_append(arg(2), arg(3), arg(4))))
        return 0
    }
    if mode == "query_set" {
        print(show(url_query_set(arg(2), arg(3), arg(4))))
        return 0
    }
    if mode == "query_remove" {
        print(show(url_query_remove(arg(2), arg(3))))
        return 0
    }
    if mode == "redacted" {
        print(show(url_redacted(arg(2))))
        return 0
    }
    if mode == "absolute" {
        print(bool_int(url_is_absolute(arg(2))))
        return 0
    }
    if mode == "default_port" {
        print(url_default_port(arg(2)))
        return 0
    }
    return 2
}
EOF
check_diff "$T/ache-url-driver.ache"
emit_diff "$T/ache-url-driver.ache"
"$SEED" emit-c "$T/ache-url-driver.ache" > "$T/ache-url-driver.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-url-driver" "$T/ache-url-driver.c"
command -v python3 > /dev/null 2>&1 || { echo "FAIL url differential needs python3"; exit 1; }
python3 - "$T/ache-url-driver" <<'PYEOF' || { echo "FAIL url differential"; exit 1; }
import random, subprocess, sys
from urllib.parse import (urlsplit, urlunsplit, urljoin, quote,
                          quote_plus, parse_qsl)
DRIVER = sys.argv[1]
fails = 0
total = 0

def run(argv):
    return subprocess.run([DRIVER] + argv, capture_output=True,
                          timeout=30)

def check(name, argv, want):
    global fails, total
    total += 1
    r = run(argv)
    got = r.stdout.decode()
    if r.returncode != 0 or r.stderr or got != want:
        fails += 1
        print("FAIL url %s %r rc=%d got %r err %r want %r"
              % (name, argv, r.returncode, got, r.stderr, want))

def bracket(s):
    return "[" + s + "]\n"

def split_want(url, scheme="", frags=True):
    try:
        u = urlsplit(url, scheme, frags)
    except ValueError:
        return None
    return ("ok\n" + bracket(u.scheme) + bracket(u.netloc) +
            bracket(u.path) + bracket(u.query) +
            bracket(u.fragment) + bracket(urlunsplit(u)))

SPLITS = [
    "HTTP://User:Pass@EXAMPLE.com:8080/a/b?x=1#frag",
    "//host/path", "mailto:a@b.com", "/a/b?c#d", "a/b", "?q=1",
    "#f", "", "http:///path", "http://[::1]:80/x",
    "http://[fe80::1%25eth0]/", "http://[v1.fe80::a+en1]/",
    "a:b/c", "1http://x", "http: //x", " http://x/y ",
    "ht\ttp://x", "http://a@b@c/", "http://user@:80/",
    "file:///etc/passwd", "http://h/%zz", "http://h/a b",
    "https://EXAMPLE.com./", "http://h:080/", "ab+c-d.e://h/p",
    "a_://h/", "a/b:c", "a:://h/", "mailto://host/path",
    "unknown://host/p", "///path", "//", "//?q", "//#f",
    "http:/example.com/path", "http:example.com/path",
    "data:text/plain;base64,SGVsbG8=", "urn:isbn:0451450523",
    "http://h/p#f?q", "a?b#c?d#e", "../up", "./dot",
    "http://ho st/pa th", "http:\\\\host\\path",
    "http://good.com\\@evil.com/", "http://h/p?", "http://h/p#",
    "http://h/p?#", "http://h:99999/", "http://h:abc/",
    "http://h:/", "ws://h/chat", "git://h/repo.git",
    "http://[::ffff:127.0.0.1]/", "http://user:pa:ss@h/",
]
for url in SPLITS:
    check("split", ["split", url], split_want(url))
for url, scheme, frags in [("rel/p", "HTTP", 1), ("//h/p", "ftp", 1),
                           ("http://h/p#f?q", "", 0),
                           ("a/b", "ht tp", 1)]:
    check("split_with", ["split_with", url, scheme, str(frags)],
          split_want(url, scheme, bool(frags)))
# Bracket and NFKC failures: Python raises, Ache returns ok=false.
for url in ["http://[::1/p", "http://[]/p", "http://[127.0.0.1]/",
            "http://[example.com]/", "http://a[b]/",
            "http://[::1]extra/", "http://us[er]@example.com/",
            "http://[1:2:3:4:5:6:7:8:9]/", "http://[::1::2]/",
            "http://[v1]/", "http://[vG.x]/",
            "http://\u2100/", "http://h\uff0fpath/"]:
    total += 1
    r = run(["split", url])
    if not r.stdout.decode().startswith("err "):
        fails += 1
        print("FAIL url split-err %r got %r" % (url, r.stdout))

BASE = "http://a/b/c/d;p?q"
REFS = ["g:h", "g", "./g", "g/", "/g", "//g", "?y", "g?y", "#s",
        "g#s", "g?y#s", ";x", "g;x", "g;x?y#s", "", ".", "./",
        "..", "../", "../g", "../..", "../../", "../../g",
        "../../../g", "/./g", "/../g", "g.", ".g", "g..", "..g",
        "./../g", "./g/.", "g/./h", "g/../h", "g;x=1/./y",
        "g;x=1/../y", "http:g", "http:", "https://x/y", "?",
        "#", "g?", "g#", "//g/../x", "///g", "////g", "a//b",
        "%2e%2e/g", "g%2fh", "g?y?z#s#t"]
for ref in REFS:
    check("join", ["join", BASE, ref],
          bracket(urljoin(BASE, ref)))
for base, ref in [("http://a/b/c?q=1#f", ""), ("http://a", "g"),
                  ("http://a/b", "g"), ("mailto:a@b", "c"),
                  ("git://a/b/c", "d"), ("ws://a/b/c", "d"),
                  ("", "g"), ("g", "h"), ("/a/b/c", "d"),
                  ("file:///a/b/c", "//h/d"),
                  ("http://user:pass@a:8080/b/c", "d")]:
    check("join2", ["join", base, ref], bracket(urljoin(base, ref)))

def netloc_want(n):
    u = urlsplit("//" + n + "/")
    try:
        port = u.port
        port = -1 if port is None else port
    except ValueError:
        port = -2
    return (bracket(u.username or "") + bracket(u.password or "") +
            str(1 if u.username is not None else 0) + "\n" +
            str(1 if u.password is not None else 0) + "\n" +
            bracket(u.hostname or "") + str(port) + "\n")

for n in ["User:Pass@EXAMPLE.com:8080", "a@b@c", "@h", "user:@h",
          ":pass@h", ":@h", "@@", "h:80@evil.com", "EXAMPLE%AB.COM",
          "[FE80::1%25ETH0]:80", "[::1]", "example.com.",
          "example.com;param", ":8080", "user@:8080", "h:", "h:0",
          "h:00080", "h:65535", "h:65536", "h:+80", "h:-1",
          "h:80x", "h:80:90", "h::80", "EXAMPLE.COM"]:
    check("netloc", ["netloc", n], netloc_want(n))

for s, safe in [("a/b c~d", "/"), ("a/b c", ""), ("~!*()'", ""),
                ("/?:@&=+$,#[]", ""), ("caf\u00e9", ""),
                ("a+b", ""), ("100%", "%")]:
    check("quote", ["quote", s, safe], bracket(quote(s, safe=safe)))
    check("quote_plus", ["quote_plus", s, safe],
          bracket(quote_plus(s, safe=safe)))

# Strict decoding is pinned, not derived: Python passes a bare %
# through and decodes %00; Ache errors, with these offsets.
for mode, s, want in [
        ("unquote", "a%2Fb+c", "ok 612f622b63\n"),
        ("unquote_plus", "a%2Fb+c", "ok 612f622063\n"),
        ("unquote", "%41%7e", "ok 417e\n"),
        ("unquote", "%", "err 0 truncated percent escape\n"),
        ("unquote", "a%1", "err 1 truncated percent escape\n"),
        ("unquote", "%G1", "err 1 invalid percent escape\n"),
        ("unquote", "%1G", "err 2 invalid percent escape\n"),
        ("unquote", "a%00b", "err 1 result contains a NUL byte\n"),
        ("unquote_plus", "%zz", "err 1 invalid percent escape\n")]:
    check(mode, [mode, s], want)

def query_want(q):
    pairs = parse_qsl(q, keep_blank_values=True)
    out = str(len(pairs)) + "\n"
    for k, v in pairs:
        out += k.encode().hex() + "=" + v.encode().hex() + "\n"
    return out

for q in ["a=1&b=two+words&a=2", "a=&b&c=3", "=v&a=1", "=",
          "a=1&&b=2", "a=1&", "", "a==b", "a+b=c+d", "a=%zz",
          "a=1;b=2", "x=%41%2f", "k"]:
    check("query", ["query", q], query_want(q))
# %00 stays literal in query decoding; Python would give a NUL.
check("query-nul", ["query", "a=%00"], "1\n61=253030\n")
for q, key in [("a=1&b=2", "b"), ("a=&b=2", "a"), ("a=1", "z"),
               ("a+b=1", "a b")]:
    pairs = parse_qsl(q, keep_blank_values=True)
    hit = [v for k, v in pairs if k == key]
    want = ("1\n" + hit[0].encode().hex() + "\n") if hit else "0\n\n"
    check("query_get", ["query_get", q, key], want)
check("query_append", ["query_append", "a=1", "b c", "d/e"],
      bracket("a=1&b+c=d%2Fe"))
check("query_append", ["query_append", "", "a", "1"], bracket("a=1"))
check("query_set", ["query_set", "a=1&b=2&a=3", "a", "x y"],
      bracket("b=2&a=x+y"))
check("query_remove", ["query_remove", "a=1&b=2&a=3", "a"],
      bracket("b=2"))
check("redacted", ["redacted", "http://user:secret@h:8080/p?q=1"],
      bracket("http://user:***@h:8080/p?q=1"))
check("redacted", ["redacted", "http://h/p"], bracket("http://h/p"))
check("absolute", ["absolute", "http://h/"], "1\n")
check("absolute", ["absolute", "/p"], "0\n")
for scheme, port in [("http", 80), ("https", 443), ("ftp", 21),
                     ("ws", 80), ("wss", 443), ("gopher", -1)]:
    check("default_port", ["default_port", scheme], str(port) + "\n")

# Seeded random URLs from pieces, split and joined both ways.
rng = random.Random(20270102)
schemes = ["http", "https", "ftp", "ws", "git", "mailto", ""]
hosts = ["example.com", "EXAMPLE.com:8080", "user@h", "u:p@h:81",
         "[::1]:80", "h", ""]
paths = ["/a/b", "/a/./b/../c", "rel", "", "/", "/x;y", "a//b"]
queries = ["", "a=1", "x=%20"]
frags = ["", "sec", "a#b"]
for _ in range(60):
    scheme = rng.choice(schemes)
    url = ""
    if scheme:
        url += scheme + ":"
    if rng.random() < 0.8:
        url += "//" + rng.choice(hosts)
    url += rng.choice(paths)
    q = rng.choice(queries)
    if q:
        url += "?" + q
    f = rng.choice(frags)
    if f:
        url += "#" + f
    want = split_want(url)
    if want is not None:
        check("split-rand", ["split", url], want)
    ref = rng.choice(REFS)
    check("join-rand", ["join", url or BASE, ref],
          bracket(urljoin(url or BASE, ref)))

print("url differential: %d cases, %d failures" % (total, fails))
sys.exit(1 if fails else 0)
PYEOF
echo "PASS url differential"
# std/http.ache is pure Ache with no main of its own; use is by
# concatenation, so the driver below is http.ache plus a main that
# dispatches on argv. The python3 block diffs response heads and
# chunked bodies against http.client, request headers against the
# email parser, status phrases against http.HTTPStatus, cookies
# against http.cookies and media parameters against email.message,
# and pins the deliberate divergences explicitly: stricter than
# Python where leniency is a smuggling risk (obs-fold, whitespace
# before a colon, bare CR, Content-Length beside
# Transfer-Encoding), OWS trimmed at both ends where http.client
# keeps trailing blanks, leading blank lines skipped as RFC 9112
# asks a server to do where http.client rejects them, RFC 9110
# reason phrases where Python still carries the old names, and
# first cookie pair winning where SimpleCookie keeps the last.
cat std/http.ache > "$T/ache-http-driver.ache"
cat >> "$T/ache-http-driver.ache" <<'EOF'

fn bool_int(b: bool) -> int {
    if b {
        return 1
    }
    return 0
}

fn show(s: string) -> string {
    return "[" + s + "]"
}

fn hex_of(s: string) -> string {
    let mut parts = split("", ",")
    let mut i = 0
    while i < len(s) {
        let b = byte_at(s, i)
        push(parts, slice("0123456789abcdef", b >> 4, (b >> 4) + 1) +
            slice("0123456789abcdef", b & 15, (b & 15) + 1))
        i += 1
    }
    return join(parts, "")
}

fn show_head(h: HttpHead) {
    if !h.ok {
        print("err " + h.error + " " + str(h.offset))
        return
    }
    print("ok")
    print(show(h.method))
    print(show(h.target))
    print(show(h.version))
    print(h.status)
    print(show(h.reason))
    print(h.body_offset)
    print(http_header_count(h.headers))
    let mut i = 0
    while i < http_header_count(h.headers) {
        print(show(http_header_name_at(h.headers, i)) + "=" +
            show(http_header_value_at(h.headers, i)))
        i += 1
    }
    print(http_framing(h.headers))
    print(http_content_length(h.headers))
    print(bool_int(http_keep_alive(h.version, h.headers)))
    print(bool_int(http_is_chunked(h.headers)))
}

fn show_result(r: HttpResult) {
    if r.ok {
        print("ok " + hex_of(r.value))
    } else {
        print("err " + r.error + " " + str(r.offset))
    }
}

fn main() -> int {
    let mode = arg(1)
    if mode == "req" {
        show_head(http_parse_request(arg(2)))
        return 0
    }
    if mode == "resp" {
        show_head(http_parse_response(arg(2)))
        return 0
    }
    if mode == "headers" {
        let h = http_parse_headers(arg(2))
        if !h.ok {
            print("err " + h.error + " " + str(h.offset))
            return 0
        }
        print("ok")
        print(h.n)
        print(h.consumed)
        print(show(h.headers))
        return 0
    }
    if mode == "chunked" {
        let c = http_decode_chunked(arg(2))
        if !c.ok {
            print("err " + c.error + " " + str(c.offset))
            return 0
        }
        print("ok")
        print(hex_of(c.body))
        print(show(c.trailers))
        print(c.consumed)
        return 0
    }
    if mode == "encode_chunked" {
        print(hex_of(http_encode_chunked(arg(2))))
        return 0
    }
    if mode == "build_req" {
        show_result(http_build_request(arg(2), arg(3), arg(4),
            arg(5), arg(6)))
        return 0
    }
    if mode == "build_resp" {
        show_result(http_build_response(parse_int(arg(2)), arg(3),
            arg(4), arg(5), arg(6)))
        return 0
    }
    if mode == "hadd" {
        show_result(http_header_add(arg(2), arg(3), arg(4)))
        return 0
    }
    if mode == "hset" {
        show_result(http_header_set(arg(2), arg(3), arg(4)))
        return 0
    }
    if mode == "hremove" {
        print(show(http_header_remove(arg(2), arg(3))))
        return 0
    }
    if mode == "hget" {
        let v = http_header_get(arg(2), arg(3))
        print(bool_int(v.found))
        print(show(v.value))
        print(show(http_header_get_all(arg(2), arg(3))))
        return 0
    }
    if mode == "htoken" {
        print(bool_int(http_has_token(arg(2), arg(3), arg(4))))
        return 0
    }
    if mode == "normalize" {
        show_result(http_normalize_headers(arg(2)))
        return 0
    }
    if mode == "redact" {
        print(show(http_redacted_headers(arg(2))))
        return 0
    }
    if mode == "canonical" {
        print(show(http_header_canonical_name(arg(2))))
        return 0
    }
    if mode == "status" {
        print(show(http_status_text(parse_int(arg(2)))))
        return 0
    }
    if mode == "method" {
        print(bool_int(http_method_safe(arg(2))))
        print(bool_int(http_method_idempotent(arg(2))))
        return 0
    }
    if mode == "media" {
        print(show(http_media_type(arg(2))))
        let v = http_media_param(arg(2), arg(3))
        print(bool_int(v.found))
        print(show(v.value))
        return 0
    }
    if mode == "cookie" {
        let v = http_cookie_get(arg(2), arg(3))
        print(bool_int(v.found))
        print(show(v.value))
        return 0
    }
    if mode == "cookie_build" {
        show_result(http_cookie_build(arg(2), arg(3)))
        return 0
    }
    if mode == "framing" {
        print(http_framing(arg(2)))
        print(http_content_length(arg(2)))
        print(bool_int(http_is_chunked(arg(2))))
        print(bool_int(http_keep_alive(arg(3), arg(2))))
        return 0
    }
    return 2
}
EOF
check_diff "$T/ache-http-driver.ache"
emit_diff "$T/ache-http-driver.ache"
"$SEED" emit-c "$T/ache-http-driver.ache" > "$T/ache-http-driver.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-http-driver" "$T/ache-http-driver.c"
command -v python3 > /dev/null 2>&1 || { echo "FAIL http differential needs python3"; exit 1; }
python3 - "$T/ache-http-driver" <<'PYEOF' || { echo "FAIL http differential"; exit 1; }
import email.message, http, http.client, io, random, subprocess, sys
from email.parser import BytesParser
from email import policy
from http.cookies import SimpleCookie
DRIVER = sys.argv[1]
fails = 0
total = 0

def run(argv):
    return subprocess.run([DRIVER] + argv, capture_output=True,
                          timeout=30)

def check(name, argv, want):
    global fails, total
    total += 1
    r = run(argv)
    got = r.stdout.decode()
    if r.returncode != 0 or r.stderr or got != want:
        fails += 1
        print("FAIL http %s %r rc=%d got %r err %r want %r"
              % (name, argv, r.returncode, got, r.stderr, want))

def bracket(s):
    return "[" + s + "]\n"

def framing_want(headers):
    # The pinned framing table, restated in Python.
    cls = [v for k, v in headers if k.lower() == "content-length"]
    tes = [t.strip().lower() for k, v in headers
           if k.lower() == "transfer-encoding"
           for t in v.split(",") if t.strip()]
    cl = -1
    for v in cls:
        for part in v.split(","):
            part = part.strip()
            if not part.isdigit():
                return "invalid", -2, 0
            if cl < 0:
                cl = int(part)
            elif cl != int(part):
                return "invalid", -2, 0
    chunked = 1 if tes and tes[-1] == "chunked" else 0
    if tes:
        if cl >= 0 or "chunked" in tes[:-1]:
            return "invalid", cl, chunked
        return ("chunked" if chunked else "close"), cl, chunked
    if cl >= 0:
        return "length", cl, 0
    return "none", -1, 0

def keep_want(version, headers):
    tokens = [t.strip().lower() for k, v in headers
              if k.lower() == "connection" for t in v.split(",")]
    if "close" in tokens:
        return 0
    if "keep-alive" in tokens:
        return 1
    return 1 if version == "1.1" else 0

def head_want(method, target, version, status, reason, headers,
              body_offset):
    framing, cl, chunked = framing_want(headers)
    out = "ok\n" + bracket(method) + bracket(target)
    out += bracket(version) + str(status) + "\n" + bracket(reason)
    out += str(body_offset) + "\n" + str(len(headers)) + "\n"
    for k, v in headers:
        out += "[" + k + "]=[" + v + "]\n"
    out += framing + "\n" + str(cl) + "\n"
    out += str(keep_want(version, headers)) + "\n"
    out += str(chunked) + "\n"
    return out

def wire_head(start, headers, ending="\r\n", blank=None):
    lines = [start] + ["%s: %s" % kv if kv[1] else "%s:" % kv[0]
                       for kv in headers]
    return ending.join(lines) + ending + (blank or ending)

# Valid requests: headers cross-checked with the email parser,
# which preserves case and order and strips the value.
REQUESTS = [
    ("GET", "/", "1.1", [("Host", "example.com")], ""),
    ("GET", "/a/b?x=1&y=two+words", "1.1",
     [("Host", "EXAMPLE.com:8080"), ("Accept", "text/html"),
      ("Accept", "*/*"), ("User-Agent", "ache-test/1.0")], ""),
    ("POST", "/submit", "1.1",
     [("Host", "h"), ("Content-Type", "application/json"),
      ("Content-Length", "7")], "{\"a\":1}"),
    ("HEAD", "http://example.com/abs", "1.0",
     [("Host", "example.com"), ("Connection", "keep-alive")], ""),
    ("OPTIONS", "*", "1.1", [("Host", "h")], ""),
    ("CONNECT", "example.com:443", "1.1",
     [("Host", "example.com:443")], ""),
    ("PUT", "/res", "1.0", [("Content-Length", "0")], ""),
    ("DELETE", "/res/1", "1.1",
     [("Host", "h"), ("Authorization", "Bearer token123")], ""),
    ("PATCH", "/p", "1.1",
     [("Host", "h"), ("Transfer-Encoding", "chunked")], ""),
    ("GET", "/empty-value", "1.1",
     [("Host", "h"), ("X-Empty", ""), ("X-Spaced", "a  b")], ""),
    ("custom-method", "/x", "0.9", [], ""),
    ("GET", "/dup-cl", "1.1",
     [("Host", "h"), ("Content-Length", "5"),
      ("Content-Length", "5")], "hello"),
    ("GET", "/close", "1.1",
     [("Host", "h"), ("Connection", "Close")], ""),
]
for method, target, version, headers, body in REQUESTS:
    start = "%s %s HTTP/%s" % (method, target, version)
    wire = wire_head(start, headers) + body
    parsed = BytesParser(policy=policy.default).parsebytes(
        wire_head("", headers).encode().split(b"\r\n", 1)[1]
        if headers else b"\r\n")
    email_headers = [(k, str(v).strip()) for k, v in parsed.items()]
    check("req-email", ["req", wire],
          head_want(method, target, version, 0, "", email_headers,
                    len(wire) - len(body)))
# Bare LF endings and leading blank lines parse the same.
wire = "\nGET /lf HTTP/1.1\nHost: h\nX-A: 1\n\n"
check("req-lf", ["req", wire],
      head_want("GET", "/lf", "1.1", 0, "",
                [("Host", "h"), ("X-A", "1")], len(wire)))
wire = "\r\nGET /skip HTTP/1.0\r\n\r\n"
check("req-skip", ["req", wire],
      head_want("GET", "/skip", "1.0", 0, "", [], len(wire)))
# OWS around a value is trimmed at both ends.
wire = "GET / HTTP/1.1\r\nHost:\t h.example \t\r\n\r\n"
check("req-ows", ["req", wire],
      head_want("GET", "/", "1.1", 0, "",
                [("Host", "h.example")], len(wire)))

# Valid responses: http.client is the oracle for version,
# status, reason and headers; its trailing-blank retention is
# normalized away, as the header documents.
class FakeSock:
    def __init__(self, data):
        self.f = io.BytesIO(data)
    def makefile(self, *a, **k):
        return self.f

RESPONSES = [
    ("1.1", 200, "OK", [("Content-Length", "2")], "hi"),
    ("1.1", 404, "Not Found", [("Content-Type", "text/plain"),
     ("Content-Length", "0")], ""),
    ("1.0", 301, "Moved Permanently",
     [("Location", "https://example.com/")], ""),
    ("1.1", 204, "No Content", [], ""),
    ("1.1", 500, "Internal Server Error",
     [("Connection", "close"), ("Content-Length", "3")], "err"),
    ("1.1", 103, "Early Hints",
     [("Link", "</style.css>; rel=preload")], ""),
    ("1.0", 200, "OK", [("Connection", "keep-alive")], ""),
    ("1.1", 418, "I'm a Teapot", [("Content-Length", "0")], ""),
    ("1.1", 200, "", [("X-A", "b")], ""),
]
for version, status, reason, headers, body in RESPONSES:
    start = "HTTP/%s %d" % (version, status)
    if reason:
        start += " " + reason
    wire = wire_head(start, headers) + body
    resp = http.client.HTTPResponse(FakeSock(wire.encode()))
    resp.begin()
    py_headers = [(k, v.strip()) for k, v in resp.getheaders()]
    check("resp", ["resp", wire],
          head_want("", "", version, status, reason, py_headers,
                    len(wire) - len(body)))
    resp.read()

# Chunked bodies: http.client decodes the body; trailers and
# the consumed offset are pinned here.
CHUNKED = [
    ("4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n", "Wikipedia", "", None),
    ("a\r\n0123456789\r\n0\r\nX-Trailer: yes\r\n\r\n", "0123456789",
     "X-Trailer: yes", None),
    ("0\r\n\r\n", "", "", None),
    ("3; ext=1; other\r\nabc\r\n2\nde\n0\n\n", "abcde", "", None),
    ("A\r\n0123456789\r\n0\r\n\r\nNEXT", "0123456789", "", 20),
    ("1\r\na\r\n1\r\nb\r\n1\r\nc\r\n0\r\n\r\n", "abc", "", None),
]
for wire, body, trailers, consumed in CHUNKED:
    raw = ("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
           + wire).encode()
    resp = http.client.HTTPResponse(FakeSock(raw))
    resp.begin()
    try:
        py_body = resp.read().decode()
    except Exception:
        # Bare-LF chunk framing: accepted here, http.client
        # cannot read it; the pinned expectation still stands.
        py_body = body
    if py_body != body:
        total += 1
        fails += 1
        print("FAIL http chunked oracle %r %r" % (wire, py_body))
    want = ("ok\n" + body.encode().hex() + "\n" + bracket(trailers)
            + str(consumed if consumed is not None else len(wire))
            + "\n")
    check("chunked", ["chunked", wire], want)
for body in ["", "x", "hello world", "a" * 300]:
    framed = (("%x\r\n%s\r\n0\r\n\r\n" % (len(body), body))
              if body else "0\r\n\r\n")
    check("encode_chunked", ["encode_chunked", body],
          framed.encode().hex() + "\n")
    check("chunked-roundtrip", ["chunked", framed],
          "ok\n" + body.encode().hex() + "\n[]\n"
          + str(len(framed)) + "\n")

# Strict rejections: error values, never traps, and the input
# is never echoed. Offsets are pinned where they are stable.
REJECTS = [
    ("req", "GET / HTTP/2\r\n\r\n", "unsupported HTTP version"),
    ("req", "GET / HTTP/1.2\r\n\r\n", "unsupported HTTP version"),
    ("req", "GET / \r\n\r\n", "malformed request line"),
    ("req", "GET  / HTTP/1.1\r\n\r\n", "invalid request target"),
    ("req", "G@T / HTTP/1.1\r\n\r\n", "invalid method"),
    ("req", "GET /a b HTTP/1.1\r\n\r\n",
     "unsupported HTTP version"),
    ("req", "GET / HTTP/1.1\r\nHost : h\r\n\r\n",
     "invalid header name"),
    ("req", "GET / HTTP/1.1\r\nHost: h\r\n folded\r\n\r\n",
     "obsolete line folding"),
    ("req", "GET / HTTP/1.1\r\nNoColonHere\r\n\r\n",
     "header line without colon"),
    ("req", "GET / HTTP/1.1\r\n: v\r\n\r\n", "invalid header name"),
    ("req", "GET / HTTP/1.1\r\nX-A: a\rb\r\n\r\n",
     "bare carriage return in header"),
    ("req", "GET / HTTP/1.1\r\nX-A: a\x01b\r\n\r\n",
     "invalid header value"),
    ("req", "GET / HTTP/1.1\r\nX-A: a\x7fb\r\n\r\n",
     "invalid header value"),
    ("req", "GET / HTTP/1.1\r\nHost: h\r\n", "incomplete head"),
    ("req", "", "incomplete head"),
    ("req", "GET / HTTP/1.1", "incomplete head"),
    ("resp", "HTTP/1.1 20 OK\r\n\r\n", "invalid status code"),
    ("resp", "HTTP/1.1 2000 OK\r\n\r\n", "invalid status code"),
    ("resp", "HTTP/1.1 abc OK\r\n\r\n", "invalid status code"),
    ("resp", "ICY 200 OK\r\n\r\n", "unsupported HTTP version"),
    ("resp", "HTTP/3 200 OK\r\n\r\n", "unsupported HTTP version"),
    ("resp", "HTTP/1.1 099 Odd\r\n\r\n", "invalid status code"),
    ("req", "\r\n\r\nGET / HTTP/1.1\r\n\r\n",
     "malformed request line"),
    ("chunked", " 3\r\nabc\r\n0\r\n\r\n", "invalid chunk size"),
    ("chunked", "3\r\nabc\r\n0\r\nContent-Length: 3\r\n\r\n",
     "framing header in trailers"),
    ("chunked", "zz\r\nabc\r\n0\r\n\r\n", "invalid chunk size"),
    ("chunked", "3\r\nabcX\r\n0\r\n\r\n",
     "chunk data not followed by line ending"),
    ("chunked", "5\r\nabc", "incomplete chunked body"),
    ("chunked", "3\r\nabc\r\n", "incomplete chunked body"),
    ("chunked", "-1\r\n\r\n", "invalid chunk size"),
    ("chunked", "fffffffffffffffff\r\n", "invalid chunk size"),
]
for mode, wire, error in REJECTS:
    total += 1
    r = run([mode, wire])
    got = r.stdout.decode()
    if r.returncode != 0 or not got.startswith("err " + error + " "):
        fails += 1
        print("FAIL http reject %s %r got %r want err %s"
              % (mode, wire, got, error))
# Caps: 101 headers and an over-long line are errors.
many = "GET / HTTP/1.1\r\n" + "".join(
    "X-H%d: v\r\n" % i for i in range(101)) + "\r\n"
total += 1
r = run(["req", many])
if not r.stdout.decode().startswith("err too many headers "):
    fails += 1
    print("FAIL http many headers %r" % r.stdout[:80])
long_line = "GET / HTTP/1.1\r\nX-A: " + "a" * 65540 + "\r\n\r\n"
total += 1
r = run(["req", long_line])
if not r.stdout.decode().startswith("err header line too long "):
    fails += 1
    print("FAIL http long line %r" % r.stdout[:80])

# Framing table, including the smuggling shapes.
FRAMING = [
    ("", "1.1", "none", -1, 0, 1),
    ("Content-Length: 5", "1.1", "length", 5, 0, 1),
    ("Content-Length: 5\nContent-Length: 5", "1.1", "length", 5, 0, 1),
    ("Content-Length: 5, 5", "1.1", "length", 5, 0, 1),
    ("Content-Length: 5\nContent-Length: 6", "1.1", "invalid", -2, 0, 1),
    ("Content-Length: -5", "1.1", "invalid", -2, 0, 1),
    ("Content-Length: 5x", "1.1", "invalid", -2, 0, 1),
    ("Content-Length: ", "1.1", "invalid", -2, 0, 1),
    ("Transfer-Encoding: chunked", "1.1", "chunked", -1, 1, 1),
    ("Transfer-Encoding: gzip, chunked", "1.1", "chunked", -1, 1, 1),
    ("Transfer-Encoding: chunked, gzip", "1.1", "invalid", -1, 0, 1),
    ("Transfer-Encoding: gzip", "1.1", "close", -1, 0, 1),
    ("Content-Length: 5\nTransfer-Encoding: chunked", "1.1",
     "invalid", 5, 1, 1),
    ("Connection: close", "1.1", "none", -1, 0, 0),
    ("Connection: keep-alive", "1.0", "none", -1, 0, 1),
    ("", "1.0", "none", -1, 0, 0),
    ("Connection: keep-alive, close", "1.1", "none", -1, 0, 0),
    ("Transfer-Encoding: ,", "1.1", "invalid", -1, 0, 1),
    ("Content-Length: 5\nTransfer-Encoding:", "1.1",
     "invalid", 5, 0, 1),
    ("Connection: keep-alive", "0.9", "none", -1, 0, 0),
]
for headers, version, framing, cl, chunked, keep in FRAMING:
    check("framing", ["framing", headers, version],
          "%s\n%d\n%d\n%d\n" % (framing, cl, chunked, keep))

# Header editing and accessors.
check("hadd", ["hadd", "Host: h", "Accept", "text/html"],
      "ok " + "Host: h\nAccept: text/html".encode().hex() + "\n")
check("hadd-empty", ["hadd", "", "X-A", ""],
      "ok " + "X-A:".encode().hex() + "\n")
check("hset", ["hset", "Accept: a\nHost: h\nAccept: b",
               "accept", "c"],
      "ok " + "Host: h\naccept: c".encode().hex() + "\n")
check("hremove", ["hremove", "Accept: a\nHost: h", "ACCEPT"],
      bracket("Host: h"))
check("hget", ["hget", "Host: h\nX-Empty:", "x-empty"],
      "1\n[]\n[]\n")
check("hget-missing", ["hget", "Host: h", "x-nope"], "0\n[]\n[]\n")
check("htoken", ["htoken", "Connection: keep-alive, Upgrade",
                 "connection", "upgrade"], "1\n")
check("htoken-no", ["htoken", "Connection: close",
                    "connection", "keep-alive"], "0\n")
check("normalize", ["normalize", "Host:  h \r\nX-A:\tb\r\n"],
      "ok " + "Host: h\nX-A: b".encode().hex() + "\n")
check("redact", ["redact",
                 "Authorization: Bearer s3cret\nHost: h\n"
                 "Cookie: a=1\nSet-Cookie: b=2"],
      bracket("Authorization: ***\nHost: h\nCookie: ***\n"
              "Set-Cookie: ***"))
for name, want in [("content-type", "Content-Type"),
                   ("x-custom-header", "X-Custom-Header"),
                   ("etag", "Etag"), ("www-authenticate",
                                        "Www-Authenticate")]:
    check("canonical", ["canonical", name], bracket(want))
for mode, argv in [("hadd", ["hadd", "", "Bad Name", "v"]),
                   ("hadd", ["hadd", "", "X-A", "a\r\nInjected: 1"]),
                   ("hadd", ["hadd", "", "X-A", " lead"]),
                   ("normalize", ["normalize", "X-A: ok\nBad: a\x02b"])]:
    total += 1
    r = run(argv)
    if not r.stdout.decode().startswith("err "):
        fails += 1
        print("FAIL http edit reject %r got %r" % (argv, r.stdout))

# Builders: exact wire bytes, round-tripped through the parsers
# above, and injection is an error value.
check("build_req", ["build_req", "GET", "/a?b=1", "", "Host: h", ""],
      "ok " + b"GET /a?b=1 HTTP/1.1\r\nHost: h\r\n\r\n".hex() + "\n")
check("build_req_body",
      ["build_req", "POST", "/s", "1.0",
       "Host: h\nContent-Length: 2", "hi"],
      "ok " + b"POST /s HTTP/1.0\r\nHost: h\r\n"
      b"Content-Length: 2\r\n\r\nhi".hex() + "\n")
check("build_resp", ["build_resp", "404", "", "",
                     "Content-Length: 0", ""],
      "ok " + b"HTTP/1.1 404 Not Found\r\n"
      b"Content-Length: 0\r\n\r\n".hex() + "\n")
check("build_resp_custom",
      ["build_resp", "599", "Custom Reason", "1.1", "", "x"],
      "ok " + b"HTTP/1.1 599 Custom Reason\r\n\r\nx".hex() + "\n")
for argv in [["build_req", "G@T", "/", "", "", ""],
             ["build_req", "GET", "/a b", "", "", ""],
             ["build_req", "GET", "/", "2", "", ""],
             ["build_req", "GET", "/", "", "X-A: a\rb", ""],
             ["build_resp", "99", "", "", "", ""],
             ["build_resp", "200", "OK\r\nInjected: 1", "", "", ""]]:
    total += 1
    r = run(argv)
    if not r.stdout.decode().startswith("err "):
        fails += 1
        print("FAIL http build reject %r got %r" % (argv, r.stdout))

# Status phrases against http.HTTPStatus, except the four
# RFC 9110 renamed, which are pinned to the new names.
RENAMED = {413: "Content Too Large", 414: "URI Too Long",
           416: "Range Not Satisfiable",
           422: "Unprocessable Content"}
for code in range(100, 600):
    try:
        phrase = http.HTTPStatus(code).phrase
    except ValueError:
        phrase = ""
    want = RENAMED.get(code, phrase)
    check("status", ["status", str(code)], bracket(want))
for method, safe, idem in [("GET", 1, 1), ("HEAD", 1, 1),
                           ("OPTIONS", 1, 1), ("TRACE", 1, 1),
                           ("PUT", 0, 1), ("DELETE", 0, 1),
                           ("POST", 0, 0), ("PATCH", 0, 0),
                           ("get", 0, 0)]:
    check("method", ["method", method], "%d\n%d\n" % (safe, idem))

# Media type and parameters against email.message.
MEDIA = [
    ("text/html; charset=utf-8", "charset"),
    ("Text/HTML; Charset=\"UTF-8\"", "charset"),
    ("multipart/form-data; boundary=abc123", "boundary"),
    ("application/json", "charset"),
    ("text/plain; format=flowed; delsp=yes", "delsp"),
    ("not-a-media-type", "x"),
    ("text/html; title=\"a; b\"", "title"),
]
for value, param in MEDIA:
    msg = email.message.Message()
    msg["Content-Type"] = value
    py_type = msg.get_content_type()
    if "/" not in value.split(";")[0]:
        py_type = ""
    py_param = msg.get_param(param)
    want = bracket(py_type) + ("1\n" if py_param is not None
                               else "0\n")
    want += bracket(py_param or "")
    check("media", ["media", value, param], want)

# Cookies against SimpleCookie; a duplicate name keeps the
# first pair here and the last there, pinned separately.
for header, name in [("a=1; b=2", "b"), ("session=abc123", "session"),
                     ("a=1; b=\"two words\"", "b"),
                     ("a=1", "missing"), ("theme=dark; lang=en", "theme")]:
    jar = SimpleCookie()
    jar.load(header)
    morsel = jar.get(name)
    want = ("1\n" if morsel else "0\n") + bracket(
        morsel.value if morsel else "")
    check("cookie", ["cookie", header, name], want)
check("cookie-dup-first", ["cookie", "a=first; a=second", "a"],
      "1\n[first]\n")
check("cookie_build", ["cookie_build", "session", "abc123"],
      "ok " + b"session=abc123".hex() + "\n")
for argv in [["cookie_build", "bad name", "v"],
             ["cookie_build", "a", "v; Path=/"],
             ["cookie_build", "a", "v w"]]:
    total += 1
    r = run(argv)
    if not r.stdout.decode().startswith("err "):
        fails += 1
        print("FAIL http cookie reject %r got %r" % (argv, r.stdout))

# Seeded random valid messages, oracle-checked the same way.
rng = random.Random(20270103)
methods = ["GET", "POST", "PUT", "DELETE", "HEAD", "OPTIONS"]
names = ["Host", "Accept", "X-Request-Id", "User-Agent",
         "Content-Type", "Cache-Control"]
values = ["example.com", "text/html", "abc-123", "no-cache",
          "application/json", "a b c"]
for _ in range(40):
    headers = []
    for _ in range(rng.randrange(0, 5)):
        headers.append((rng.choice(names), rng.choice(values)))
    method = rng.choice(methods)
    target = "/" + rng.choice(["a", "a/b", "x?y=1", ""])
    version = rng.choice(["1.0", "1.1"])
    wire = wire_head("%s %s HTTP/%s" % (method, target, version),
                     headers)
    check("req-rand", ["req", wire],
          head_want(method, target, version, 0, "", headers,
                    len(wire)))
for _ in range(40):
    headers = []
    for _ in range(rng.randrange(0, 5)):
        headers.append((rng.choice(names), rng.choice(values)))
    status = rng.choice([200, 201, 301, 400, 404, 500, 503])
    reason = http.HTTPStatus(status).phrase
    version = rng.choice(["1.0", "1.1"])
    wire = wire_head("HTTP/%s %d %s" % (version, status, reason),
                     headers)
    resp = http.client.HTTPResponse(FakeSock(wire.encode()))
    resp.begin()
    py_headers = [(k, v.strip()) for k, v in resp.getheaders()]
    check("resp-rand", ["resp", wire],
          head_want("", "", version, status, reason, py_headers,
                    len(wire)))
    resp.read()

print("http differential: %d cases, %d failures" % (total, fails))
sys.exit(1 if fails else 0)
PYEOF
echo "PASS http differential"
# Runnable example programs that do real work: examples/wc.ache is
# standalone; examples/json-pretty.ache and examples/csv-sum.ache
# are main-only files built by concatenation over std/json.ache
# and std/csv.ache, the documented way to use the library. Each is
# diffed against the tool it mirrors: wc(1) in the C locale,
# Python json.dumps(indent=2, ensure_ascii=False), and a Python
# csv float sum. Known divergences are pinned as such, not hidden:
# NUL input traps (Ache strings cannot hold NUL), integers past
# int64 print in float form, and non-finite CSV fields are errors.
"$SEED" emit-c examples/wc.ache > "$T/ache-ex-wc.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-ex-wc" "$T/ache-ex-wc.c"
cat std/json.ache examples/json-pretty.ache > "$T/ache-ex-json-pretty.ache"
check_diff "$T/ache-ex-json-pretty.ache"
emit_diff "$T/ache-ex-json-pretty.ache"
"$SEED" emit-c "$T/ache-ex-json-pretty.ache" > "$T/ache-ex-json-pretty.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-ex-json-pretty" "$T/ache-ex-json-pretty.c"
cat std/csv.ache examples/csv-sum.ache > "$T/ache-ex-csv-sum.ache"
check_diff "$T/ache-ex-csv-sum.ache"
emit_diff "$T/ache-ex-csv-sum.ache"
"$SEED" emit-c "$T/ache-ex-csv-sum.ache" > "$T/ache-ex-csv-sum.c"
cc -O2 -Wall -Wextra -Werror -o "$T/ache-ex-csv-sum" "$T/ache-ex-csv-sum.c"
command -v python3 > /dev/null 2>&1 || { echo "FAIL examples differential needs python3"; exit 1; }
command -v wc > /dev/null 2>&1 || { echo "FAIL examples differential needs wc"; exit 1; }
python3 - "$T/ache-ex-wc" "$T/ache-ex-json-pretty" "$T/ache-ex-csv-sum" "$T" <<'PYEOF' || { echo "FAIL examples differential"; exit 1; }
import csv, io, json, os, subprocess, sys

wc_bin, jp_bin, cs_bin, scratch = sys.argv[1:5]
total = 0
fails = 0

def run(argv, data):
    return subprocess.run(argv, input=data, capture_output=True, timeout=30)

def check(label, cond, detail=b""):
    global total, fails
    total += 1
    if not cond:
        fails += 1
        print("FAIL examples %s %r" % (label, detail[:200]))

# wc: numbers must match wc(1) under LC_ALL=C; column padding and
# the trailing name are the only allowed differences.
wc_cases = [
    b"", b"\n", b"hello", b"hello\n", b"hello world\nfoo bar baz\n",
    b"  spaced   out  \n\n\ttabs\tand\rcarriage\r\n",
    b"one\vtwo\fthree\n", b"no trailing newline here",
    "caf\xc3\xa9 \xe2\x82\xac\n".encode("latin1"),
    b"a" * 5000 + b"\n" + b"b " * 2000,
    bytes(range(1, 128)),
]
env = dict(os.environ, LC_ALL="C")
for i, data in enumerate(wc_cases):
    mine = run([wc_bin], data)
    ref = subprocess.run(["wc"], input=data, capture_output=True,
                         timeout=30, env=env)
    got = [int(x) for x in mine.stdout.split()]
    want = [int(x) for x in ref.stdout.split()]
    check("wc stdin %d" % i, mine.returncode == 0 and got == want,
          mine.stdout + b" vs " + ref.stdout)
path = os.path.join(scratch, "ache-ex-wc-input.txt")
with open(path, "wb") as f:
    f.write(b"alpha beta\ngamma\n")
mine = run([wc_bin, path], b"")
check("wc file", mine.returncode == 0 and
      mine.stdout == ("2 3 17 " + path + "\n").encode(), mine.stdout)
check("wc usage", run([wc_bin, "a", "b"], b"").returncode == 2)
check("wc nul traps", run([wc_bin], b"a\x00b").returncode == 1)

# json-pretty: stdout byte-identical to json.dumps with indent=2
# and ensure_ascii=False, plus the trailing newline print adds.
json_cases = [
    "null", "true", "42", "-0.0", "2.5", "1e20", '"plain"',
    '"esc \\" \\\\ \\n \\t \\u00e9"',
    "[]", "{}", "[1,2,3]", '{"a":1,"b":[true,null]}',
    '{"nested":{"deep":[[[{"x":[]}]]]},"empty":{},"list":[[],{}]}',
    '{"dup":1,"dup":2}', '  {  "spaced"  :  [ 1 , 2 ] }  ',
    '"caf\\u00e9 \\u20ac \\ud83d\\ude00"',
    "[0.1, 100.0, 1.5e-7, 123456789012345678]",
    '{"": "empty key", "a/b": {"": []}}',
]
for i, text in enumerate(json_cases):
    data = text.encode()
    mine = run([jp_bin], data)
    want = (json.dumps(json.loads(text), indent=2,
                       ensure_ascii=False) + "\n").encode()
    check("json-pretty %d" % i,
          mine.returncode == 0 and mine.stdout == want,
          mine.stdout + b" vs " + want)
for i, text in enumerate(["{", "[1,]", "nul", '{"a":}', "01", ""]):
    mine = run([jp_bin], text.encode())
    check("json-pretty invalid %d" % i,
          mine.returncode == 1 and mine.stdout == b"" and
          mine.stderr.startswith(b"json-pretty: "), mine.stderr)
check("json-pretty usage", run([jp_bin, "a", "b"], b"").returncode == 2)

# csv-sum: stdout is repr of the Python float sum of the named
# column; empty rows are skipped on both sides.
csv_cases = [
    ("amount", "name,amount\napple,1.5\npear,2.25\nfig,3\n"),
    ("n", "n\n1\n2\n3\n"),
    ("x", "a,x,b\n1,0.1,9\n2,0.2,9\n"),
    ("v", 'k,v\n"a,b","2.5"\n"c\nd",1.5\n'),
    ("v", "v\r\n1.5\r\n2.5\r\n"),
    ("v", "v\n\n5\n\n7\n"),
    ("v", "v\n-1.5\n1.5\n"),
    ("v", "v\n1e3\n2.5e-2\n"),
    ("v", "v\n"),
    ("v", "v\n" + "0.1\n" * 10),
]
for i, (column, text) in enumerate(csv_cases):
    mine = run([cs_bin, column], text.encode())
    rows = list(csv.reader(io.StringIO(text)))
    col = rows[0].index(column)
    want = repr(float(sum(float(r[col]) for r in rows[1:] if r))) + "\n"
    check("csv-sum %d" % i,
          mine.returncode == 0 and mine.stdout.decode() == want,
          mine.stdout + b" vs " + want.encode())
check("csv-sum missing column",
      run([cs_bin, "nope"], b"a,b\n1,2\n").returncode == 2)
check("csv-sum usage", run([cs_bin], b"").returncode == 2)
for i, text in enumerate(["v\nabc\n", "v\ninf\n", "v\n\nx\n",
                          "a,v\n1\n", 'v\n"unterminated\n']):
    mine = run([cs_bin, "v"], text.encode())
    check("csv-sum bad %d" % i,
          mine.returncode == 1 and mine.stdout == b"", mine.stderr)

print("examples differential: %d cases, %d failures" % (total, fails))
sys.exit(1 if fails else 0)
PYEOF
echo "PASS examples gallery"
# Docs snippets: every fenced block in docs/getting-started.md
# and docs/language.md is executed here. Convention: an `ache`
# block is a complete program, `ache-std-json`/`ache-std-csv`/
# `ache-std-builder`/`ache-std-test`/`ache-std-args`/`ache-std-text`/
# `ache-std-time`/`ache-std-path`/`ache-std-hash`/`ache-std-regex`/
# `ache-std-collections`/`ache-std-encoding`/`ache-std-math`/
# `ache-std-fs`/`ache-std-url`/`ache-std-http`
# prepend that std/ file (concatenation is
# how the library is used), and a `sh` block runs with bash -e
# in one shared scratch tree holding seed/ache.c and
# examples/hello.ache, in document order, so the getting-started
# narrative (build the compiler, then use it) works as written.
# Every snippet must be followed by a `text` block holding its
# exact expected stdout. The snippet count is pinned: adding or
# removing a docs example updates it in the same commit, and a
# docs edit that breaks an example fails here, not for a reader.
command -v python3 > /dev/null 2>&1 || { echo "FAIL docs snippets need python3"; exit 1; }
mkdir -p "$T/docs-snips"
python3 - "$T/docs-snips" <<'PYEOF' || { echo "FAIL docs snippet extraction"; exit 1; }
import os, re, sys
out = sys.argv[1]
manifest = []
for doc in ["docs/getting-started.md", "docs/language.md"]:
    with open(doc) as f:
        text = f.read()
    blocks = re.findall(r"```([a-z0-9-]+)\n(.*?)```", text, re.S)
    i = 0
    while i < len(blocks):
        tag, body = blocks[i]
        if tag not in ("ache", "ache-std-json", "ache-std-csv",
                       "ache-std-builder", "ache-std-test",
                       "ache-std-args", "ache-std-text", "ache-std-time",
                       "ache-std-path", "ache-std-hash", "ache-std-regex",
                       "ache-std-collections", "ache-std-encoding",
                       "ache-std-math", "ache-std-fs", "ache-std-url",
                       "ache-std-http",
                       "sh"):
            print("FAIL docs snippet: unknown fence tag %r in %s" % (tag, doc))
            sys.exit(1)
        if i + 1 >= len(blocks) or blocks[i + 1][0] != "text":
            print("FAIL docs snippet without expected output: %s block %d"
                  % (doc, i))
            sys.exit(1)
        n = len(manifest)
        src = os.path.join(out, "snip%d.src" % n)
        exp = os.path.join(out, "snip%d.expected" % n)
        with open(src, "w") as f:
            f.write(body)
        with open(exp, "w") as f:
            f.write(blocks[i + 1][1])
        manifest.append("%s %s %s" % (tag, src, exp))
        i += 2
if len(manifest) != 28:
    print("FAIL docs snippet count %d, want 28" % len(manifest))
    sys.exit(1)
with open(os.path.join(out, "manifest"), "w") as f:
    f.write("\n".join(manifest) + "\n")
print("docs snippets: %d extracted" % len(manifest))
PYEOF
# The builtin list in docs/language.md must name every builtin:
# a new builtin that is not documented fails here.
while read -r docs_name; do
    grep -q "\`$docs_name(" docs/language.md \
        || { echo "FAIL builtin $docs_name not documented in docs/language.md"; exit 1; }
done < "$T/ache-names-seed.txt"
mkdir -p "$T/docs-sh/seed" "$T/docs-sh/examples"
cp seed/ache.c "$T/docs-sh/seed/"
cp examples/hello.ache "$T/docs-sh/examples/"
while read -r docs_tag docs_src docs_exp; do
    case "$docs_tag" in
        sh)
            (cd "$T/docs-sh" && $TO bash -e "$docs_src" > out.txt 2> err.txt) \
                || { echo "FAIL docs sh snippet $docs_src"; cat "$T/docs-sh/err.txt"; exit 1; }
            diff "$docs_exp" "$T/docs-sh/out.txt" \
                || { echo "FAIL docs sh snippet output $docs_src"; exit 1; }
            ;;
        ache|ache-std-*)
            case "$docs_tag" in
                ache) cp "$docs_src" "$docs_src.ache" ;;
                ache-std-json) cat std/json.ache "$docs_src" > "$docs_src.ache" ;;
                ache-std-csv) cat std/csv.ache "$docs_src" > "$docs_src.ache" ;;
                ache-std-builder) cat std/builder.ache "$docs_src" > "$docs_src.ache" ;;
                ache-std-test) cat std/test.ache "$docs_src" > "$docs_src.ache" ;;
                ache-std-args) cat std/args.ache "$docs_src" > "$docs_src.ache" ;;
                ache-std-text) cat std/text.ache "$docs_src" > "$docs_src.ache" ;;
                ache-std-time) cat std/time.ache "$docs_src" > "$docs_src.ache" ;;
                ache-std-path) cat std/path.ache "$docs_src" > "$docs_src.ache" ;;
                ache-std-hash) cat std/hash.ache "$docs_src" > "$docs_src.ache" ;;
                ache-std-regex) cat std/regex.ache "$docs_src" > "$docs_src.ache" ;;
                ache-std-collections) cat std/collections.ache "$docs_src" > "$docs_src.ache" ;;
                ache-std-encoding) cat std/encoding.ache "$docs_src" > "$docs_src.ache" ;;
                ache-std-math) cat std/math.ache "$docs_src" > "$docs_src.ache" ;;
                ache-std-fs) cat std/fs.ache "$docs_src" > "$docs_src.ache" ;;
                ache-std-url) cat std/url.ache "$docs_src" > "$docs_src.ache" ;;
                ache-std-http) cat std/http.ache "$docs_src" > "$docs_src.ache" ;;
            esac
            "$SEED" emit-c "$docs_src.ache" > "$docs_src.c" \
                || { echo "FAIL docs snippet emit $docs_src"; exit 1; }
            cc -O2 -Wall -Wextra -Werror -o "$docs_src.bin" "$docs_src.c" \
                || { echo "FAIL docs snippet cc $docs_src"; exit 1; }
            $TO "$docs_src.bin" > "$docs_src.out" \
                || { echo "FAIL docs snippet run $docs_src"; exit 1; }
            diff "$docs_exp" "$docs_src.out" \
                || { echo "FAIL docs snippet output $docs_src"; exit 1; }
            ;;
    esac
done < "$T/docs-snips/manifest"
echo "PASS docs snippets"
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
fi
echo "ALL TESTS PASS"
