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
program; compile it with the stage0 compiler (`ache build`)
like any driver. The unified binary's output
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

## Verification status

Emitting a binary for a target is not the same as
that binary being proven to run. In the test suite,
`linux-x86_64` output is executed on the host.
`linux-arm64` and `linux-riscv64` output is executed
under qemu user-mode emulation when qemu is
installed, and `wasm32-wasi` output under Node's
WASI preview1 host when Node is installed; when
those tools are absent the execution checks are
skipped, not faked -- check the `PASS`/`SKIP ...
execution` lines in the test log. `freebsd-x86_64`
output is executed only when the test host is
FreeBSD amd64. `windows-x86_64`, `macos-arm64`, and
`android-arm64` output is validated structurally
only (format parsing, signature-hash recomputation
for macOS, disassembly spot-checks, determinism,
subset rejection): no Windows machine, Mac, or
Android device/emulator has run these binaries yet,
and loader acceptance is unproven. The macOS binary
is ad-hoc signed by the compiler itself; the Android
binary is a standalone PIE for shell-style contexts
(adb shell, Termux), not an app-embeddable artifact.

Every target except `linux-x86_64` compiles a subset
of the language (see each driver header under
`compiler/native/`): at most six parameters, a fixed
16 MiB allocation arena that is never freed, and no
file IO or most builtins. Programs outside a
target's subset are rejected before any output is
written.
