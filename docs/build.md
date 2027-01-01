# Building with `ache build --target`

One binary builds for every native target:

```
ache build --target <target> <input.ache> -o <output>
```

`--target=<target>`, `--output <output>`, and
`--output=<output>` are accepted spellings; `-f` /
`--force` replaces an existing output; `--` ends flag
parsing. The target is always named explicitly: there
is no default target and no plain two-positional form,
so a build never silently produces a binary for the
wrong machine.

## Targets

| Target | Output | Subset |
| --- | --- | --- |
| `linux-x86_64` | ELF64 executable | full native subset |
| `windows-x86_64` | PE32+ executable | int/float/string/array/map/struct/enum/match |
| `macos-arm64` | Mach-O executable, ad-hoc signed | int/float/string/array/map/struct/enum/match |
| `linux-arm64` | ELF64 executable | int/string/array/map |
| `wasm32-wasi` | WebAssembly module (WASI preview1) | int/string/array/map |
| `linux-riscv64` | ELF64 executable | int/string/array/map |
| `freebsd-x86_64` | ELF64 executable | int/string/array/map |
| `android-arm64` | ELF64 PIE for the Android linker | int/string/array/map |

A program outside a target's subset is rejected
cleanly (`<target> subset: ...`, exit 1) before any
output is written. See each driver header under
`compiler/native/` for the exact subset.

## Output rules

Arguments are fully validated before any file is
touched. An existing output is refused without
`--force`; output equal to the input, a directory, or
a non-regular file is refused always. Bytes are
compiled fully in memory, written to
`<output>.ache-tmp`, and renamed over the output, so a
failed compile never truncates an existing file.
Executable outputs get their execute bit set; PE and
wasm outputs do not.

Exit codes follow the seed convention: 0 success
(silent) and help/version, 1 source errors, 2 usage
and IO errors. Diagnostics go to stderr; help and
version go to stdout.

## How the unified binary is assembled

Each target driver is a standalone Ache program
(parser + format writer + driver, marker-sliced as in
`tests/run.sh`). `tools/assemble-build.py` concatenates
all eight drivers with per-target prefixed top-level
names behind the dispatcher in
`compiler/native/build.ache`, producing one Ache
program; compile it with the seed (`check`, then
`emit-c`) like any driver. The unified binary's output
for a target is byte-identical to that target's
standalone driver output, which `tests/run.sh` pins.
The `linux-x86_64` chunk also carries the checker
(the slice of `compiler/check.ache` after its checker
marker), so that target runs the full checker before
lowering, exactly like the native bootstrap CLI in
`compiler/native/cli.ache` (`ache build <file.ache>
[-o <output>]`, Linux x86-64 only, no `--target`).
The other drivers validate their own subset and
reject anything outside it, including every reserved
builtin name they do not dispatch.

Only the `linux-x86_64` output and the `wasm32-wasi`
module (under a WASI host) are executed by the test
suite on a Linux x86-64 machine. The Windows, macOS,
Linux arm64, riscv64, FreeBSD and Android outputs are
validated structurally (format parsing, disassembly,
determinism, CLI and rejection parity); running them
on their own systems is not proven by these tests.
