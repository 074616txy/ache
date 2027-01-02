# Runtime benchmarks

`bench/run.sh` (C mirror embedded; the tree
bans .c files outside the conversion samples) times the same eight shapes in Ache and in C,
built two ways (`-O2` and `-O2 -march=native`), and prints
median wall times with Ache/C ratios. It builds the current
compiler from source first, so the numbers track the tree it
runs in.

```sh
bench/run.sh            # all shapes, 9 interleaved rounds
bench/run.sh fib dot    # a subset
ROUNDS=15 bench/run.sh  # more rounds (minimum 9)
```

## How a shape is kept honest

- `n` and `seed` arrive via argv in both programs, so neither
  compiler can constant-fold the work.
- Data shapes (arraysum, dot, mapkey) fill from the same
  64-bit LCG in both programs.
- Every shape prints one checksum. The harness runs all three
  binaries once and refuses to time a shape whose checksums
  disagree.
- Timing rounds interleave the three binaries in rotated
  order; the reported number is the median of at least 9.

## Shapes

| shape | work |
|---|---|
| fib | naive recursive fib(n) |
| loopsum | sum of `i ^ k` over n iterations |
| muladd | `acc = (acc * 33 + i) & mask`, dependency chain |
| arraysum | n passes summing a 1M-element LCG array |
| dot | n passes of dot product over two 1M LCG arrays |
| leafcall | n iterations through four small leaf functions |
| splitjoin | n rounds of split + join on an ~11.8 KB string |
| mapkey | n lookups of ~48-byte keys in an 8192-entry map |

## Where the two sides are not the same code

- splitjoin: Ache calls the `split`/`join` builtins; C has no
  counterpart, so the embedded C mirror hand-rolls it with
  malloc/strndup segments and frees them each round. The C
  side pays allocator costs the Ache side may or may not pay
  inside its builtins.
- mapkey: Ache uses the builtin map; C uses a hand-rolled
  open-addressing table with FNV-1a over the full key. Hash
  function and probe behavior differ by construction.
- Everything else is the same algorithm line for line. C
  inlining (leafcall) and vectorization (arraysum, dot,
  loopsum) are part of what the ratios measure, not noise to
  remove; the `-march=native` column shows how much of the
  gap is instruction set rather than code generation.

Setup inside a shape (array fill, key construction, map
insertion) is included in the timed run on both sides; sizes
keep it small next to the measured loop.
