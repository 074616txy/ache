# Ache

A language with a story.

Ache is a small, statically typed, self-hosting programming language for
small cloud dev machines: light, dense, connected. The compiler exists
twice — a single-file C seed (`seed/ache.c`) and a self-hosted version
written in Ache itself (`compiler/*.ache`) — and the test suite holds the
two to byte-identical output. Programs compile to self-contained C, or
pack into deterministic `.acheb` modules (see [FORMAT.md](FORMAT.md)).

```ache
fn fib(n: int) -> int {
    if n < 2 {
        return n
    }
    return fib(n - 1) + fib(n - 2)
}

fn main() {
    print("hello ache")
    for i in 0..10 {
        print(fib(i))
    }
}
```

## Quick start

You need a C compiler and a Unix-like system. There is no build system;
the seed is one C file with no dependencies:

```sh
cc -O2 -Wall -Wextra -Werror -o seed/ache seed/ache.c
```

Compile and run a program (Ache emits C, `cc` does the rest):

```sh
./seed/ache emit-c examples/fib.ache > /tmp/fib.c
cc -O2 -Wall -Wextra -Werror -o /tmp/fib /tmp/fib.c
/tmp/fib
```

Generated C is designed to compile clean under `-Wall -Wextra -Werror`.

## Tools

```
usage: ache lex|parse|check|emit-c <file> | pack <in> <out.acheb> | info|dump <file.acheb>
```

| Command | What it does |
|---|---|
| `ache lex <file>` | Print one token per line: `KIND line:col text` |
| `ache parse <file>` | Print the AST as an S-expression (no semantic checks) |
| `ache check <file>` | Type-check; prints `ok` on success |
| `ache emit-c <file>` | Print self-contained C to stdout (redirect to a file) |
| `ache pack <in> <out.acheb>` | Check and pack into a deterministic `.acheb` module |
| `ache info <file.acheb>` | Validate a module and print its sections and checksums |
| `ache dump <file.acheb>` | Validate a module and print its AST (same output as `parse`) |

`ache --help` prints the usage line; `ache --version` prints the
version. Exit codes: `0` success, `1` source
or module error, `2` usage or I/O error. Modules are recognized by magic
bytes, never by file name.

## Layout

- `seed/ache.c` — the seed compiler: lexer, parser, checker, C emitter,
  and the `.acheb` reader/writer in one file.
- `seed/lex.c` — a small standalone lexer from the first milestone. It
  predates some syntax (hex literals, `<<`/`>>`, …); `ache lex` is the
  reference.
- `compiler/lex.ache`, `parse.ache`, `check.ache`, `emit.ache` — the
  self-hosted front end and C emitter. Each is a complete Ache program
  whose output must match the seed byte for byte.
- `compiler/elf.ache` — a native back end in progress: an x86-64 encoder
  and ELF64 writer, written in Ache, that currently emits a fixed demo
  program (no `cc`/`as`/`ld` involved).
- `examples/` — small programs. All run end to end except
  `hello.ache`, which shows aspirational syntax (modules, lambdas,
  `?.`) that the parser accepts but the checker rejects for now.
- `tests/run.sh` — the whole test suite in one shell script.
- `FORMAT.md` — the `.acheb` module format.
- `LANGUAGE.md` — the language reference: types, syntax, and every
  built-in function.

## Self-hosting

The seed compiles the Ache-written compiler, and the test suite diffs
the two implementations against each other — tokens, ASTs, diagnostics,
and generated C, byte for byte — including a fixed-point check where
the Ache-written emitter compiles itself twice and must produce
identical output both times. Any language change has to land in both
implementations at once; see [CONTRIBUTING.md](CONTRIBUTING.md).

## Tests

```sh
bash tests/run.sh
```

Run it from the repository root on Linux (the native ELF section needs
Linux x86_64; everything else is portable Unix). It builds `seed/ache`,
runs the examples, diffs seed against self-hosted tools, and exercises
the language and runtime. Success prints `ALL TESTS PASS`.

## License

Licensed under either of

- Apache License, Version 2.0 ([LICENSE-APACHE](LICENSE-APACHE))
- MIT license ([LICENSE-MIT](LICENSE-MIT))

at your option.
