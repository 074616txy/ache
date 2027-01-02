# Getting started with Ache

Ache is pre-1.0. A new checkout starts from the checked-in
stage0 compiler,
`bootstrap/ache-linux-x86_64`, and that compiler builds
programs and rebuilds itself with no C toolchain. This
page shows exactly that path, as it works today. Every
fenced code block on this page is extracted and run by
the test suite, so what you see is what the current
compiler does.

## Prerequisites

- Linux x86-64. The stage0 binary is that platform's
  compiler; its SHA-256 is pinned in
  `bootstrap/manifest.toml` and verified by the test
  suites before they run it.
- `bash` and the usual Unix tools if you want to run the
  test suite (`./tests/run.sh` from the repository root;
  a green run ends with `ALL TESTS PASS`). The suite also
  uses `python3`.

## What is trusted

`bootstrap/ache-linux-x86_64` is a binary, so a new user
trusts that file. The tests refuse any other bytes. After
that, the compiler is rebuilt from the Ache sources and
the rebuilt binary must match a second and third
generation byte for byte. Anyone who still has an older
Ache, or the last commit that contained the C seed, can
rebuild stage0 and compare the hash. The C sources are
not a build input.

## Build the compiler and run hello

From the repository root:

```sh
cp bootstrap/ache-linux-x86_64 ./ache
chmod +x ./ache
./ache build examples/hello.ache -o hello
./hello
```

```text
hello, ache!
ache 1
ache 2
ache 3
```

`ache build` writes a native executable. The same steps work
for any `.ache` file, including your own. There is no
`ache run` command yet.

Note that `examples/hello.ache` is the runnable hello program.
`examples/vision/hello.ache` is a not-yet-runnable sketch kept
for lexer/parser test coverage; `check` rejects it.

## Your first program

A program is a set of function definitions; execution starts at
`main`. Parameters always carry their type, and a function that
returns a value declares it with `->`.

```ache
fn greet(name: string) -> string {
    return "hello, " + name + "!"
}

fn main() {
    let name = "ache"
    print(greet(name))
    for i in 1..4 {
        print(name + " " + str(i))
    }
}
```

```text
hello, ache!
ache 1
ache 2
ache 3
```

`let` binds an immutable local; `let mut` binds one you can
assign to. `for i in 1..4` walks the half-open range 1, 2, 3.
`print` writes its argument plus a newline. Comments start with
`//`.

## Checking without compiling

`ache check <file>` type-checks a program and prints `ok` when
it passes. Diagnostics go to stderr in the form
`error <line>:<col>: <message>` and the exit code is 1. Usage
and IO errors (unknown command, missing file) exit with code 2.

The compiler also has a binary module format, `.acheb`:
`ache pack <in.ache> <out.acheb>` writes one, and
`ache info <file.acheb>` / `ache dump <file.acheb>` inspect it.
`ache lex <file>` and `ache parse <file>` dump tokens and the
syntax tree. `ache --help` prints the one-line usage summary and
`ache --version` prints the version.

```sh
./ache --version
./ache check examples/hello.ache
./ache pack examples/hello.ache hello.acheb
./ache info hello.acheb
```

```text
ache 0.1.0-dev
ok
hello.acheb: 340 bytes (source 208), 16 strings, crc32 971d6c86
  module version: 5
  section 0 type=2 offset=30 length=73 crc32=a5f83df6 ok
  section 1 type=1 offset=103 length=228 crc32=971d6c86 ok
  section 2 type=3 offset=331 length=9 crc32=bbe6fd52 ok
  source fnv1a64: c22152ee10ab4941
```

## Where to go next

- [language.md](language.md) tours the language as it exists
  today: types, control flow, structs, enums, match, arrays,
  maps, the full builtin list, and the pure-Ache standard
  library files in `std/`.
- `examples/` holds small runnable programs (`fib`, `arrays`,
  `maps`, `structs`, `enums`, `match`, `strings`, `globals`,
  `types`, `io`, `defer`, and `modules/main.ache` for
  `use` imports), each with its expected output in `tests/`.
  A few examples (`async`, `channels`, `generics`, `interp`,
  `lambdas`, `patterns`, `traits`) check today but are
  outside the native build subset, so `ache build` rejects
  them with a `native subset:` diagnostic for now; their
  `tests/*.expected` goldens pin the intended output.
- `tools/ache-pkg` is the package manager for path/git
  dependencies; see [pkg.md](pkg.md). Editor support is in
  [lsp.md](lsp.md), and the agent-facing conversion server
  in [mcp.md](mcp.md).
- `CONTRIBUTING.md` describes building, testing, and the
  differential-testing rules changes are held to.
