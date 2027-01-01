# Contributing to Ache

## The one rule: two implementations, byte-identical

The language is implemented twice:

- `seed/ache.c` — the C seed compiler.
- `compiler/lex.ache`, `parse.ache`, `check.ache`, `emit.ache` — the
  same front end and emitter written in Ache.

`tests/run.sh` diffs them against each other: tokens, ASTs, diagnostics
(stdout, stderr, and exit code), and generated C must match byte for
byte, and the Ache-written emitter must reach a fixed point compiling
itself. A language change that only lands on one side will fail the
suite. In practice:

- New syntax or semantics: update the seed and the matching
  `compiler/*.ache` tools together.
- New built-in function: the name list is written three times
  (`is_builtin_name` in the seed, `is_reserved` in `check.ache` and
  `emit.ache`) and the suite diffs the three lists. The checker
  signature tables and the runtime prelude in both emitters must agree
  too. If the native back end implements it, `compiler/elf.ache` joins
  the change.
- Changed diagnostics: error text is compared byte for byte, so update
  both sides in the same commit.

## Building and testing

No build system; the seed is one C file:

```sh
cc -O2 -Wall -Wextra -Werror -o seed/ache seed/ache.c
bash tests/run.sh
```

Run the suite from the repository root. It rebuilds `seed/ache`, writes
scratch files under `/tmp/ache-*`, and needs a normal Unix environment
with `/proc` (a few tests read `/dev/stdin` and `/proc/version`); the
native ELF section additionally needs Linux x86_64 and is skipped
elsewhere. Generated C must compile clean under
`-O2 -Wall -Wextra -Werror` — warnings are failures.

Exit-code convention everywhere: `0` success, `1` source/module error or
runtime trap, `2` usage or I/O error. A crash is never a pass.

## Adding a test

Tests live inline in `tests/run.sh`; there is no registry. Add a block
near the related feature, following the existing pattern:

1. A comment stating the semantics and the boundary being pinned.
2. A positive case: write the program to `/tmp/ache-<name>.ache`,
   `emit-c`, compile with `-Wall -Wextra -Werror`, run it, and compare
   stdout line for line.
3. `check_diff` and `emit_diff` on the same file, so the seed and the
   self-hosted tools are locked together.
4. Negative cases with exact expectations: `reject "<label>" '<source>'`
   for compile-time rejection (plus `check_diff` on the reject file),
   and for runtime traps assert the exact exit code and stderr text —
   never just "nonzero".

## Commit style

One line, `<area>: <lowercase imperative phrase>`, no trailing period:

```
builtin: swap exchanges two array elements
lang: add %= compound assignment
tests: a crash is not a rejection in run.sh
seed: checked allocation throughout the compiler
```

Areas in use include `native`, `stdlib`, `runtime`, `codegen`, `check`,
`tests`, `builtin`, `seed`, `lex`, `emit`, `module`, `lang`, `docs`.
State the behavior and its boundary in the title; keep the diff to one
change.

## Examples and docs

Runnable examples go in `examples/` with a matching
`tests/<name>.expected`, wired into the example block of `run.sh`.
`examples/hello.ache` is aspirational syntax (modules, lambdas, `?.`)
that does not compile yet — don't present it as runnable. Language
changes should update [LANGUAGE.md](LANGUAGE.md); module-format changes
update [FORMAT.md](FORMAT.md).
