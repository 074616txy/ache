#!/bin/sh
set -e
cc -O2 -Wall -Wextra -Werror -o seed/ache seed/ache.c
./seed/ache lex examples/hello.ache | diff - tests/hello.tokens
./seed/ache parse examples/hello.ache | diff - tests/hello.ast
./seed/ache parse examples/types.ache | diff - tests/types.ast
./seed/ache parse examples/match.ache | diff - tests/match.ast
printf 'let x = "unterminated\n' > /tmp/ache-bad.ache
if ./seed/ache lex /tmp/ache-bad.ache 2>/dev/null; then echo "FAIL bad string"; exit 1; fi
printf 'fn main( { }\n' > /tmp/ache-bad3.ache
if ./seed/ache parse /tmp/ache-bad3.ache 2>/dev/null; then echo "FAIL bad syntax"; exit 1; fi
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
./seed/ache pack examples/fib.ache /tmp/ache-fib.acheb > /dev/null
./seed/ache info /tmp/ache-fib.acheb > /dev/null
./seed/ache dump /tmp/ache-fib.acheb > /tmp/ache-dump.txt
./seed/ache parse examples/fib.ache | diff - /tmp/ache-dump.txt
cp /tmp/ache-fib.acheb /tmp/ache-renamed.txt
./seed/ache info /tmp/ache-renamed.txt > /dev/null
cp examples/fib.ache /tmp/ache-fake.acheb
if ./seed/ache info /tmp/ache-fake.acheb 2>/dev/null; then echo "FAIL text accepted as module"; exit 1; fi
# many shallow unary ops must not trip the nesting limit
{ echo 'fn main() {'; i=0; while [ $i -lt 300 ]; do echo '    print(-1)'; i=$((i+1)); done; echo '}'; } > /tmp/ache-unary.ache
./seed/ache parse /tmp/ache-unary.ache > /dev/null
# compiler written in Ache: lexer and parser must match the seed exactly
./seed/ache emit-c compiler/lex.ache > /tmp/ache-lex.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-lex /tmp/ache-lex.c
./seed/ache emit-c compiler/parse.ache > /tmp/ache-parse.c
cc -O2 -Wall -Wextra -Werror -o /tmp/ache-parse /tmp/ache-parse.c
for f in examples/*.ache compiler/*.ache; do
    ./seed/ache lex "$f" > /tmp/ache-seed.tokens
    /tmp/ache-lex "$f" > /tmp/ache-self.tokens
    diff /tmp/ache-seed.tokens /tmp/ache-self.tokens
    ./seed/ache parse "$f" > /tmp/ache-seed.ast
    /tmp/ache-parse "$f" > /tmp/ache-self.ast
    diff /tmp/ache-seed.ast /tmp/ache-self.ast
done
if /tmp/ache-parse /tmp/ache-bad3.ache 2>/dev/null; then echo "FAIL ache parser accepted bad syntax"; exit 1; fi
echo "ALL TESTS PASS"
