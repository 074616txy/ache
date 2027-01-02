# Contributing to Ache

Thanks for helping. Ache is pre-1.0 and moves in small, verified
steps; the rules below are how the repository actually works.

## Bootstrapping the compiler

From the repository root, on Linux x86-64:

```sh
cp bootstrap/ache-linux-x86_64 ./ache
chmod +x ./ache
```

`bootstrap/ache-linux-x86_64` is the stage0 compiler. Tests
pin its SHA-256. It is trusted because that hash is checked
before any test runs, and because stage0 must rebuild the
compiler sources to a binary that rebuilds itself identically.
It is not produced by a C toolchain in this tree: the
compiler seed is gone. The only remaining `.c` files are
conversion fixtures under `tools/ache-mcp/samples/`.

The test suite copies stage0 into its own per-run scratch
directory so parallel runs never collide.

## Running the tests

From the repository root:

```sh
./tests/run.sh
```

A green run ends with `ALL TESTS PASS`. Run it before every commit
and before opening a pull request; a commit with red tests does
not land.

Both suites build into a per-run scratch directory under `TMPDIR`
(or `/tmp` when it is unset) and run the binaries they build there,
so `TMPDIR` must be on an exec-capable filesystem with room to
spare. If it points at a `noexec` mount (or a nearly full one),
the suites fail for environmental reasons; point `TMPDIR` at an
exec-capable directory and rerun.

### Native tests (opt-in)

The native subset bootstrap needs Linux x86-64, so it is not part
of the default run. Opt in either through the main suite:

```sh
ACHE_NATIVE=1 ./tests/run.sh
```

or directly:

```sh
./tests/native.sh
```

With `ACHE_NATIVE=1`, a skipped or incomplete native run fails
the suite instead of passing quietly. Run directly, `native.sh`
skips (exit 0) off Linux x86-64, so check for its
`PASS native fixed point: three identical generations` and
`ALL NATIVE TESTS PASS` lines rather than trusting the exit code
alone. If your change touches native code, this suite must pass;
otherwise say so in the pull request.

### Z3 proof tests (optional)

`tests/z3_proof.ache` checks decoded native integer codegen
templates (branch condition codes, constant folding, shifts,
checked division and modulo) against Z3 bit-vector obligations,
each paired with a negative control. It runs as part of
`tests/native.sh` when python3 and libz3 are present and skips
otherwise; `ACHE_Z3=1` makes a skip a failure. The driver is
Ache; `tests/z3_oracle.py` is only a thin libz3 oracle it
invokes through `proc_run`, since there is no z3 command-line
solver to call and Ache cannot dlopen libz3. The claim covers
only those templates under their stated register assumptions, not
the whole compiler. A changed byte pattern fails the check: update
the template and the model together, or remove the obligation.

### Bootstrap tests

`tests/bootstrap.ache` rebuilds the current compiler from the
frozen historical seed through the bridge revisions pinned in
`bootstrap/manifest.toml`, and requires the result to be
byte-identical to the daily build path. Build it with the
unified current compiler (`ache build --target linux-x86_64
tests/bootstrap.ache -o bootstrap-test`), then run it. It needs those
revisions in the local git history (a full clone). The rules
behind it -- the Bootstrap Subset compiler sources may use,
and the two-stage rule for new language features -- are in
`docs/build.md` under "Bootstrap contract". A change that
makes the compiler sources use a newer feature must move
`minimum_direct_rev` there first and keep this suite green.

## Small steps

One small, verified step per commit. Keep each commit (and each
pull request) to a single change that can be reviewed and tested
on its own, with the tests green before you commit. Split
unrelated changes into separate commits and pull requests.

## Differential testing

Ache is self-hosting, so behavior is pinned by differential
tests, not by eyeballing output. If your change alters behavior,
add or update differential cases that hold the implementations to
each other:

- stage0 and the self-hosted compiler must agree
  byte-for-byte on stdout and stderr, with identical exit codes;
- a program built by stage0 and the same program built by the
  rebuilt compiler must agree the same way.

A divergence is a bug in one side or the other; do not paper over
it by relaxing a comparison.

## Pull requests

- Summarize what changed and why, and link any related issue.
- State how you tested: `tests/run.sh` green, plus
  `tests/native.sh` (or `ACHE_NATIVE=1 ./tests/run.sh`) when
  native code was touched, and which differential cases you
  added or updated when behavior changed. Mark anything that
  does not apply as N/A rather than leaving it blank.
- Keep the executable bit on shell scripts (`tests/run.sh`,
  `tests/native.sh`, and any new `.sh` file): each must stay mode
  `100755` in the git index, and CI checks this. If it is ever
  lost, restore it with:

  ```sh
  git update-index --chmod=+x tests/run.sh
  ```

## Mirroring

Language semantics live in the self-hosted compiler
(`compiler/*.ache`). A semantics change is not done until
stage0 and the rebuilt compiler agree and the differential
tests prove it. Likewise, a change to the `.acheb` module
format updates `FORMAT.md` in the same commit as the code.
After a compiler change, rebuild `bootstrap/ache-linux-x86_64`
with the current compiler and update the pinned hash in both
test suites in the same commit.

## Commit messages

One line, lowercase `scope: subject`, stating the behavior or
invariant the commit establishes:

```text
seed: drop the drifted standalone lexer
tests: opt into the native suite with ACHE_NATIVE=1
check: diverging bodies satisfy definite return
```

## License

Ache is dual-licensed under MIT OR Apache-2.0, at the recipient's
option. Unless you explicitly state otherwise, a contribution
intentionally submitted for inclusion in Ache is licensed the
same way, with no additional terms.

## Security reports

Do not open a public issue or pull request describing a
vulnerability. Report it privately as described in
[SECURITY.md](SECURITY.md).
