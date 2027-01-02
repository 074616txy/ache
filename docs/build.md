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
| `windows-x86_64` | PE32+ executable | int/float/string/array/map/struct/enum/match/proc_run |
| `macos-arm64` | Mach-O executable, ad-hoc signed | int/float/string/array/map/struct/enum/match/proc_run |
| `linux-arm64` | ELF64 executable | int/string/array/map/proc_run |
| `wasm32-wasi` | WebAssembly module (WASI preview1) | int/string/array/map |
| `linux-riscv64` | ELF64 executable | int/string/array/map |
| `freebsd-x86_64` | ELF64 executable | int/string/array/map |
| `android-arm64` | ELF64 PIE for the Android linker | int/string/array/map/proc_run |

A program outside a target's subset is rejected
cleanly (a `<driver> subset: ...` diagnostic, exit 1)
before any output is written. See each driver header
under `compiler/native/` for the exact subset.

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
`tests/run.sh`). `tools/assemble-build.ache` (built with the
stage0 compiler) concatenates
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
FreeBSD amd64. `android-arm64` output is validated
structurally only (format parsing, disassembly
spot-checks, determinism, subset rejection, and the
entry stub's `rt_sigaction` sequence ignoring SIGPIPE
and SIGXFSZ): no Android device/emulator has run these
binaries yet, and loader acceptance is unproven.
`windows-x86_64` output gets the same structural
validation in the test suite (including the `.pdata`
unwind tables and page probing of large stack frames),
and the `tests/platform-real.sh windows-x86_64` probe
set -- recursion, arrays, maps, stderr, non-ASCII
output, deep recursion, a trap, a closed pipe (producer
exits 2 with the write-failure message), struct, enum
with float payload, match, float printing, join, a
six-argument call, a large stack frame, and `proc_run`
(PATH search, exit codes, environment, redirection,
timeout) -- passed on
real Windows x86_64 hardware (Windows 11, build
26100, MSYS2/Git Bash host, 2027-01-02), proving loader
acceptance for those probe binaries. That run does not
prove distribution readiness: the PE is unsigned (no
Authenticode signature or publisher identity), and
SmartScreen behaviour for a downloaded copy, installer
packaging, and antivirus acceptance are untested. `macos-arm64` output gets the
same structural validation in the test suite (including
signature-hash recomputation), and the
`tests/platform-real.sh macos-arm64` probe set --
recursion, arrays, maps, stderr, non-ASCII output,
deep recursion, a trap, a closed pipe, struct, enum,
match, float, a six-argument call, a large stack
frame, proc_run, and ad-hoc signature verification --
passed
on real Apple Silicon hardware (macOS 26.6.2,
Darwin arm64, 2027-01-02), proving kernel/dyld
acceptance for those probe binaries. That run does
not prove distribution readiness: the binary is
ad-hoc signed by the compiler itself, not Developer
ID-signed, notarized, or packaged for distribution,
and Gatekeeper acceptance of a downloaded,
quarantined copy is untested (the test machine had
SIP and Gatekeeper assessments disabled). The Android
binary is a standalone PIE for shell-style contexts
(adb shell, Termux), not an
app-embeddable artifact.

`tests/platform-real.sh` is the real-hardware harness
for `macos-arm64`, `windows-x86_64`, and
`linux-arm64`: run it on a machine that actually is
the target and it builds probe programs (recursion,
arrays, maps, stderr, non-ASCII output, deep
recursion, closed pipe, plus struct/enum/match/float
and a large-stack-frame probe on Windows and macOS,
a six-argument call, a large stack frame, and ad-hoc
signature verification), runs them, and checks
stdout, stderr, and exit codes exactly. Targets that do not match the
host are reported as `SKIP`, never as `PASS`; naming
a target explicitly makes a host mismatch a failure,
so a real-machine CI leg cannot silently skip.

Every target except `linux-x86_64` compiles a subset
of the language (see each driver header under
`compiler/native/`): at most six parameters, a fixed
16 MiB allocation arena that is never freed, and no
file IO or most builtins. Programs outside a
target's subset are rejected before any output is
written.

## Test suites: shell originals and Ache shadows

Three shell suites remain, 27,842 lines in total:
`tests/run.sh` (17,713), `tests/native.sh` (9,477),
and `tests/platform-real.sh` (652). Each has an Ache
shadow -- `tests/run.ache` (2,116 lines),
`tests/native.ache` (909), and
`tests/platform-real.ache` (196), 3,221 lines in
total -- built and run in addition to the shell
originals (`run.sh` builds the first and third,
`native.sh` the second), which stay authoritative;
no shell block has been deleted on a shadow's
say-so yet. (The bootstrap suite is the exception:
it is already `tests/bootstrap.ache` only, with no
shell version. See the bootstrap contract below.)

| Shadow | Covered | Still shell only |
| --- | --- | --- |
| `run.ache` (18 groups) | Pure checks: builtin-name, reserved-word, reserved-type-name and `init_depth` sync guards; every builtin documented in `docs/language.md`; VS Code files exist with the language id and grammar path; no C sources. Child-process corpora: 11 examples against goldens, lex/parse fixtures, pack/dump round trip, the full 375-case reject corpus, an 8-case accept corpus, a 14-case CLI contract, and the `check_diff` slices below | Everything else in `run.sh`, including the per-target driver checks and structural validation above, the format-constants, loader, stdlib-differential, docs-snippet, fmt and MCP groups, and the VS Code strict-JSON, grammar and `node --check` checks beside the file-existence ones |
| `native.ache` (11 of 171 `PASS` groups) | Assembly markers, stage0 manifest hash, three-generation fixed point, seed native backend, seed output mode/symlink contract, size and cold self-compile, CLI contract, `check` against the seed, plain builds, default output naming, no-C-toolchain builds, selective-runtime ELF sizes and runtime closure probes | The other 160 `PASS` groups, including the five CLI output-contract groups (unreadable input, bad source keeps output, output onto input, broken-symlink temp/mode, rebuild/unwritable) interleaved between default naming and no-toolchain, the Z3 leg, and the builtin-by-builtin native corpus |
| `platform-real.ache` | Host detection and target selection (non-matching hosts report `SKIP`; naming a target explicitly makes a host mismatch fail), and the first three probes (recursion/arrays/maps, stderr with non-ASCII output, deep recursion) cross-built for `macos-arm64`, `windows-x86_64` and `linux-arm64` -- 9 builds, 0 executions | All real-hardware probe execution (14 `PASS` sites in `platform-real.sh`, reached per matching target), the remaining probes, and Rosetta host detection (`Darwin/x86_64` on Apple Silicon), which the shadow does not mirror |

### `check_diff` coverage in `run.sh`

`run.sh` has 620 `check_diff` call sites (623
mentions: the definition, two comments, and the
calls). By argument: 328 on the shared reject file,
271 on a named scratch fixture, 10 with a loop
variable in the fixture name, 7 on a checked-in
`examples/` file, 3 on a `$f` loop variable, and 1
inside the `deep_reject` helper. The shadow covers
344 of the 620 sites: all 328 reject-file sites
(327 reject cases carry `check_diff` parity; one
site re-checks the previous reject file), the
examples/compiler glob site, the type-name (6
fixtures), position (24) and diverging-body (14,
run once where the shell runs div1-7 then div1-14)
loop sites, and the 11 named-fixture sites of the
37-site tail corpus (its 26 reject sites are
already counted in the reject corpus). The
remaining 276 sites are 260 named-fixture, 6
loop-variable, 7 `examples/`, 2 `$f` (the neg and
shadow lists) and 1 helper site. Those need their
fixture generation ported with them: the named
fixtures are built by `printf`/heredoc/`awk`/`cat`
earlier in the file, often reused or mutated
between checks and interleaved with build/run and
`emit_diff` assertions, so the `check_diff` line
alone is rarely the whole block.

### What could be deleted next, and what blocks it

In order of increasing entanglement, once a shadow
has proven itself:

1. The pure checks in `run.sh` (sync guards,
   documented builtins, VS Code existence, no C
   sources). The one coupling: the documented-
   builtins check reads the name list the sync
   guard writes, so those two go together or the
   list generation moves.
2. `reject`/`check_diff` pairs in `run.sh` (375
   cases, 327 with parity), pair by pair where the
   shared reject file is not read again afterwards.
   They are scattered through the file, interleaved
   with accept blocks that stay.
3. The `check_diff` loops of the first portion
   (examples/compiler, type-name, position,
   diverging). Only the loops go: the surrounding
   verdict, diagnostic-text and build/run
   assertions are not all in the shadow (the
   position diagnostics are; the diverging
   build/run checks are not).
4. The shadowed CLI/build/default-naming/
   no-toolchain and selective-runtime groups in
   `native.sh`. The fixed-point head cannot go:
   the shell builds N3 to build the shadow, and
   the rest of the suite runs that N3 from the
   staged work directory. The `cli/` fixtures
   (`hello.ache`, `recur.ache`, `arrays.ache`,
   `typeerr.ache`) are also reused by the
   unshadowed output-contract groups between them.
5. Nothing in `platform-real.sh` yet: see the
   dispatch blockers below.

### Dispatch blockers: `proc_run` is not enough

The shadows drive child processes through the
`proc_run` builtin, dispatched on five targets:

| Target | `proc_run` |
| --- | --- |
| `linux-x86_64`, `windows-x86_64`, `macos-arm64`, `linux-arm64`, `android-arm64` | dispatched (native runtime) |
| `wasm32-wasi`, `linux-riscv64`, `freebsd-x86_64` | reserved name, not dispatched: rejected as outside the subset |

The remaining subset drivers keep `proc_run` in
their reserved name list, so a program calling it
is rejected cleanly with that driver's subset
diagnostic rather than miscompiled. But no subset
driver dispatches the argument, environment or
file builtins the shadows also need, so today every
shadow is built for `linux-x86_64` only, whatever
`proc_run` does. The smallest shadow,
`platform-real.ache`, is missing exactly ten
builtins on each of `windows-x86_64`,
`macos-arm64` and `linux-arm64`: `arg`,
`arg_count`, `clear`, `env_get`, `file_size`,
`is_file`, `mkdir_all`, `pid`, `read_file` and
`write_file` -- and beyond builtins it uses
`[string]` parameters and mutable globals, which
the subset drivers also reject (arrays are locals
only; globals are constant-initialized). Until
those land on the Mac, Windows and arm64 drivers,
real-hardware probe execution stays in shell.
`proc_run` also postdates the stage0 seed, so the
shadows are built with a current compiler --
`run.ache` and `platform-real.ache` with the unified
binary, `native.ache` with the just-proven N3
generation -- never with the seed directly.

## Bootstrap contract

The compiler must stay rebuildable from a fixed,
historical starting point, not only from itself. Three
identical self-built generations prove a fixed point;
they do not prove the compiler is faithful to its
sources, and they say nothing about whether an older
compiler can still build the current sources. That
second property is the one that silently breaks when
the compiler sources start using a language feature
the previous compiler does not know yet, so it is
pinned explicitly.

`bootstrap/manifest.toml` is the contract. It names:

- a **frozen seed**: a historical revision whose
  `seed/native_build.c` (the native compiler emitted
  as C) is compiled on its own, with no hand-written
  C compiler involved, as stage 0. The frozen seed is
  never regenerated; moving it would move the trust
  root.
- **bridges**: historical revisions built in order,
  each by the previous stage, ending with a compiler
  that builds the current sources directly.
- **`minimum_direct_rev`**: the oldest compiler
  revision known to build the current compiler
  sources in one step.

`tests/bootstrap.ache` enforces it: frozen seed, then
each bridge, then the current sources iterated to a
fixed point, and the result must be byte-identical
to the daily build path (the pinned stage0 compiler
building the current sources). It needs the pinned
revisions in the local git history, so it runs in CI
on a full checkout; a missing revision is a failure,
not a skip. `tests/native.sh` remains the
current-version fixed-point and drift check.

### The Bootstrap Subset

Compiler sources (`compiler/check.ache`,
`compiler/elf.ache`, `compiler/native/lower.ache`,
`compiler/module.ache`, `compiler/driver.ache`, as
assembled by the marker recipe in `tests/native.sh`)
may only use
language features the `minimum_direct_rev` compiler
accepts. Today that subset is small, because the
compiler is written with parallel arrays and maps
rather than the richer types it implements: `int`,
`bool`, and `string` values, with `float` only as an
inferred local; `[int]` and `[string]` arrays,
including one array-typed parameter; string-to-int
maps through the map builtins; `let` annotations
only to type empty array literals; functions of at
most six parameters, with forward references and
recursion; `if`/`while`/`for`-in over string arrays;
and compound assignment (`+=`, `-=`, `*=`). The
assembled compiler uses no structs, enums, `match`,
lambdas, generics, or imports, and calls only about
forty of the builtins. Growing any of that is a
subset change and follows the two-stage rule below.
The operational definition is the pinned compiler
itself: if it rejects the assembled compiler
sources, the subset was exceeded, whatever this list
says.

### Two-stage rule for new features

A new language feature lands in the compiler first,
in a change whose compiler sources do not use it.
Only a later change may use it in the compiler
sources, and that change must first move
`minimum_direct_rev` (adding a bridge if the chain
needs one) and keep the bootstrap suite green.
Using a feature in the compiler sources in the same
change that introduces it breaks every older
compiler's ability to build the tree, and the break
is usually discovered years later, when the
intermediate revisions needed to repair it may no
longer build.

### What is trusted

A user with only Ache sources cannot start; the
trust root can be shrunk and published, not removed.
The daily path trusts the pinned stage0 compiler
binary. The audit path trusts the frozen historical
seed, the bridge sources, and the host C toolchain
for stage 0 only; every later stage runs with no C
toolchain on `PATH`. Byte-identity between the two
paths is evidence the chain is intact, not proof
against a self-propagating malicious compiler (the
trusting-trust problem); that would need an
independent implementation and diverse
double-compiling, which this contract does not claim.
