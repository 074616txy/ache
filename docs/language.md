# The Ache language today

This is a tour of what the compiler in this repository actually
accepts and runs, not a specification of where the language is
going. Every fenced `ache` block below is a complete program
that the test suite extracts, compiles, runs, and compares
against the `text` block that follows it. Blocks tagged
`ache-std-json`, `ache-std-csv`, `ache-std-builder`,
`ache-std-test`, `ache-std-args`, `ache-std-text`,
`ache-std-time`, `ache-std-path`, `ache-std-hash`,
`ache-std-regex`, `ache-std-collections`,
`ache-std-encoding`, `ache-std-math`,
`ache-std-fs`, `ache-std-url`, or
`ache-std-http` are run
with the corresponding `std/` file concatenated above them,
which is how the standard library is used today.

## Types and arithmetic

The scalar types are `int` (signed 64-bit, wrapping on
overflow), `float` (IEEE double), `bool`, and `string` (a byte
string; it cannot contain a NUL byte). Locals get their type
from their initializer; function parameters and return types are
written out. A `let` may carry a type annotation
(`let x: int = 41`); it must match the initializer exactly,
it never converts. Declared struct and enum names annotate
the same way (`let p: Point = Point(1, 2)`), and a different
struct or enum is a mismatch. The names `byte` and `bytes` are
reserved type names but not types yet: no struct, enum, trait,
generic, or module alias may take them, and writing one in type
position is an error naming today's spelling. Binary data is an
`[int]` whose values are bytes (0..255); see `to_bytes` below.
Ordinary variables and functions may still be called `byte` or
`bytes`, exactly as they may be called `int`.

```ache
fn main() {
    let total = 40 + 2
    let ratio = 1.5 * 4.0
    let ready = total > 0 && !false
    print(total)
    print(ratio)
    print(ready)
    print(9223372036854775807 + 1)
    print(-7 / 2)
    print(-7 % 3)
    print(1 + 2.5)
}
```

```text
42
6.0
1
-9223372036854775808
-3
-1
3.5
```

Integer division truncates toward zero and `%` takes the sign
of the dividend. Mixing `int` and `float` in arithmetic
promotes to `float`, but comparing them with `==` is a type
error. Division or remainder by zero, and shifts outside
0..63, trap at runtime: a message on stderr and exit code 1.
Bitwise operators are `&`, `|`, `^`, `<<`, `>>`; comparisons
are `==`, `!=`, `<`, `<=`, `>`, `>=` (numbers only for
ordering; strings support `==` and `!=`); logic is `&&`, `||`,
`!`. Compound assignment `+=`, `-=`, `*=`, `/=`, `%=` works on
mutable locals, globals, fields, and elements.

`print` accepts an `int`, `float`, `bool`, or `string` and adds
a newline. Floats print in shortest round-trip form (the
same spelling as `str_float`), so `3.0` prints as `3.0` and
`0.1 + 0.2` as `0.30000000000000004`; bools print as `1`
and `0`.

## Strings

Strings concatenate with `+` (both sides must be strings;
convert numbers with `str`). They are immutable values, indexed
by byte through builtins rather than subscripting.

```ache
fn main() {
    let name = "ache"
    print("hello " + name)
    print(len(name))
    print(name == "ache")
    print(slice(name, 1, 3))
    print(byte_at(name, 0))
    print(upper(name))
    let parts = split("ache,is,here", ",")
    print(join(parts, " "))
    print(parse_int("42") + 1)
}
```

```text
hello ache
4
1
ch
97
ACHE
ache is here
43
```

String literals support exactly the escapes `\n`, `\t`, `\r`,
`\\`, and `\"`; there are no char literals. Lengths and
`slice`/`byte_at` indices are bytes, not characters, so they
can split a multi-byte UTF-8 sequence. A string is a NUL-free
byte string, not guaranteed valid UTF-8: `chr(200)` and
`from_bytes([255])` produce invalid bytes without trapping
(only NUL is excluded -- `chr(0)` and a 0 in `from_bytes`
trap). Code that needs real text validates and cuts with the
`text_utf8_*` functions in `std/text.ache` or the `enc_utf8_*`
functions in `std/encoding.ache`; raw bytes with NULs belong
in `[int]` byte arrays (`to_bytes`/`read_bytes`/`write_bytes`).

Building a long string with `s += chunk` in a loop copies the
whole string every time. Use the builder in `std/builder.ache`
for that (see the standard library section below).

## Control flow

`if` / `else if` / `else`, `while`, and `for` over a half-open
range `lo..hi` or over an array. `break` and `continue` work
in both loop forms. Conditions must be `bool`.

```ache
fn fib(n: int) -> int {
    if n < 2 {
        return n
    }
    return fib(n - 1) + fib(n - 2)
}

fn main() {
    for i in 0..8 {
        print(fib(i))
    }
    let mut total = 0
    let mut i = 1
    while i <= 100 {
        total += i
        i += 1
    }
    print(total)
    if total == 5050 {
        print("sum ok")
    } else {
        print("sum wrong")
    }
}
```

```text
0
1
1
2
3
5
8
13
5050
sum ok
```

Recursion is fine. A function whose return type is declared
must return on every path; the checker enforces that. Keep a
return value on the same line as `return`: a bare `return`
in a function with a declared return type is an error, even
with an expression on the next line.

## Arrays

Array literals hold all `int`, all `string`, all `float`, or
all `bool` elements; those are the four array types today (no
nested or struct-element arrays). Arrays may appear in type
position, including parameters, return values, struct fields,
and enum payloads. Indexing is
bounds-checked and traps with the index and length on stderr.

```ache
fn main() {
    let mut xs = [3, 1, 4, 1, 5]
    push(xs, 9)
    print(len(xs))
    print(xs[0] + xs[5])
    sort(xs)
    print(xs[0])
    print(xs[5])
    let mut total = 0
    for x in xs {
        total += x
    }
    print(total)
    print(pop(xs))
    print(len(xs))
}
```

```text
6
12
1
9
23
9
5
```

A bare `[]` is an int array, but at a typed boundary
(annotation, argument, return, field, payload) it fits any of
the four array types, so `let mut xs: [string] = []` is an
empty string array.
Iterating an array walks a snapshot taken at loop entry:
pushing inside does not extend the loop, and element writes
are not seen by later iterations (they still land in the
array itself).

Arrays are reference-like: binding another name to an array
aliases the same storage, so a `push` through one name is
visible through the other; assignment, argument passing,
returns, struct fields, and enum payloads all share the
storage the same way, and rebinding one name never touches
the other. There is no copy-on-write. Mutating builtins
(`push`, `pop`, `insert`, `remove_at`, `clear`, `truncate`,
`swap`, `sort`, `sort_strings`, `reverse`) and element
assignment require a mutable binding.

An immutable binding is a view, not a snapshot: it cannot
mutate, but it observes every later write made through a
mutable alias. A mutable binding may only receive storage
that does not alias an immutable value -- a fresh literal, a
fresh-container builtin (`split`, `slice`, `map_keys`,
`map_new`, `copy`, and their kin), or an alias of an already
mutable binding. Binding a mutable alias of an immutable
array, a parameter (parameters are immutable views), a field
extraction, or a match binder is rejected; `copy(xs)` is the
way to get an independent, mutable array. A user function's
return value counts as possibly aliasing a parameter or a
global, so it cannot be bound mutably even when the callee
returns a fresh literal: bind it immutably, or bind
`copy(...)` of it.

## Maps

A map is a string-to-`int` dictionary. That is the only map
type today. In type position it is written `map[string,int]`;
bare `map` is not a type.

```ache
fn main() {
    let mut counts = map_new()
    map_set(counts, "ache", 3)
    map_set(counts, "blood", 2)
    map_set(counts, "ache", 4)
    print(map_get(counts, "ache"))
    print(map_has(counts, "rust"))
    print(map_len(counts))
    let keys = map_keys(counts)
    print(keys[0])
    print(keys[1])
}
```

```text
4
0
2
ache
blood
```

`map_keys` returns the keys sorted. `map_get` on a missing key
traps (`key not found: <key>`, exit code 1). When a key may be
absent, `map_get_opt(m, key) -> Option[int]` is the recoverable
form: `Some(value)` on a hit (a stored 0 is `Some(0)`), `None`
on a miss, never a trap, in one probe. `map_get_or(m, key,
fallback)` returns the fallback on a miss instead, and
`map_has` tests presence without reading the value.

Maps follow the same aliasing rules as arrays: binding,
assignment, parameters, and returns share the one map, an
immutable name observes later `map_set` writes but cannot
make them, a mutable alias of an immutable map is rejected,
and `copy(m)` is an independent map. Values are `int`, so
there is no nested container inside a map value to share.
`map_keys` and `map_values` return fresh snapshot arrays
that may be bound mutably; mutating them does not touch the
map, and later map writes do not extend them.

## Structs

Structs are plain records with typed fields, constructed
positionally. They have value semantics: assignment and
argument passing copy. The copy is shallow: scalar fields
become independent, but an array or map field still aliases
the same container, so `push` or `map_set` through the copy's
field is visible through the original (replacing the field
itself, `q.xs = [9]`, is not). Extracting a container field
gives an immutable view that cannot be bound mutably, and a
mutable struct may not be built from or assigned from a
container that aliases an immutable value; a struct returned
from a user function likewise cannot be bound mutably when
it holds a container. To detach a copied struct's
containers, copy the fields too: `q.xs = copy(q.xs)`.

```ache
struct Point {
    x: int,
    y: int
}

fn dist2(p: Point) -> int {
    return p.x * p.x + p.y * p.y
}

fn main() {
    let p = Point(3, 4)
    print(p.x)
    print(dist2(p))
    let mut q = p
    q.x = 6
    q.y = 8
    print(dist2(q))
    print(dist2(p))
}
```

```text
3
25
100
25
```

## Enums and match

Enums are tagged unions. A variant carries at most one payload,
and the payload type is a scalar or a scalar-element array.
`match` is an expression; arms are patterns, a payload binder,
or the wildcard `_`, which must come last. Matching an enum
must be exhaustive unless a wildcard arm is present.

```ache
enum Shape {
    Circle(float),
    Square(float),
    Point
}

fn area(s: Shape) -> float {
    return match s {
        Shape.Circle(r) => 3.0 * r * r,
        Shape.Square(side) => side * side,
        Shape.Point => 0.0
    }
}

fn grade(score: int) -> string {
    return match score {
        100 => "perfect",
        0 => "zero",
        _ => "somewhere in between"
    }
}

fn main() {
    print(area(Shape.Circle(2.0)))
    print(area(Shape.Square(3.0)))
    print(area(Shape.Point))
    print(grade(100))
    print(grade(55))
    print(Shape.Point == Shape.Point)
}
```

```text
12.0
9.0
0.0
perfect
somewhere in between
1
```

Enums compare with `==` and `!=`: same variant and equal
payload. Structs, arrays, and maps do not support `==`.

## Globals

Top-level `let` and `let mut` declare globals, initialized in
source order before `main` runs. A function called from a
global initializer may not touch a global that is not
initialized yet; the checker rejects that.

```ache
let mut counter = 0
let name = "ache"

fn bump() -> int {
    counter += 1
    return counter
}

fn main() {
    print(name)
    print(bump())
    print(bump())
    print(counter)
}
```

```text
ache
1
2
2
```

## Builtins

There are 143 builtin functions. Their names are reserved: you
cannot declare a function, variable, field, or variant with one
of these names. Signatures below use `[int]` and `[string]` for
the two array types and `map[string,int]` for the string-to-int
map.

Output, input, and process:

- `print(x)` -- write an int, float, bool, or string plus newline
- `eprint(x)` -- same, to stderr
- `exit(code: int)` -- exit with that code
- `arg(i: int) -> string`, `arg_count() -> int` -- command line
- `read_line() -> string`, `read_stdin() -> string`

Strings:

- `len(s) -> int` -- byte length (also array length)
- `byte_at(s, i: int) -> int`, `slice(s, lo: int, hi: int)` -- string or array slice
- `chr(n: int) -> string`, `str(n: int) -> string`
- `parse_int(s) -> int`, `parse_float(s) -> float`,
  `str_float(x: float) -> string`
- `parse_int_or(s, fallback: int) -> int`,
  `parse_float_or(s, fallback: float) -> float` -- parse, or
  the fallback instead of trapping
- `split(s, sep) -> [string]`, `join(xs: [string], sep) -> string`,
  `fields(s) -> [string]` -- split on whitespace runs,
  `lines(s) -> [string]` -- split into lines
- `split_once(s, sep) -> [string]`,
  `rsplit_once(s, sep) -> [string]` -- cut at the first or
  last separator only
- `strip_prefix(s, prefix) -> string`,
  `strip_suffix(s, suffix) -> string` -- remove if present
- `starts_with(s, prefix) -> bool`, `ends_with(s, suffix) -> bool`,
  `index_of_from(s, sub, from: int) -> int` -- strings only
- `contains(x, v) -> bool`, `count(x, v) -> int`,
  `index_of(x, v) -> int`, `last_index_of(x, v) -> int` --
  substring search on a string, or element search on an
  `[int]`, `[string]`, `[bool]`, or `[float]` array. Float
  search equality is IEEE `==`, like scalar equality: NaN
  never matches, not even itself, and `-0.0` matches `0.0`
- `replace(s, from, to) -> string`, `repeat(s, n: int) -> string`
- `trim(s) -> string`, `trim_start(s) -> string`,
  `trim_end(s) -> string`, `trim_chars(s, chars) -> string`,
  `pad_left(s, width: int, pad) -> string`,
  `pad_right(s, width: int, pad) -> string`
- `upper(s) -> string`, `lower(s) -> string`,
  `capitalize(s) -> string`
- `is_digit(b: int) -> bool`, `is_alpha(b: int) -> bool`,
  `is_space(b: int) -> bool`, `is_upper(b: int) -> bool`,
  `is_lower(b: int) -> bool`, `is_alnum(b: int) -> bool`,
  `is_hex_digit(b: int) -> bool` -- byte classification
- `to_bytes(s) -> [int]`, `from_bytes(xs: [int]) -> string`

Arrays (mutating ones need a mutable binding):

- `push(xs, v)`, `pop(xs)` -- append and remove-last
- `insert(xs, i: int, v)`, `remove_at(xs, i: int)`
- `clear(xs)`, `truncate(xs, n: int)`, `swap(xs, i: int, j: int)`
- `sort(xs)` -- int, float, or bool arrays;
  `sort_strings(xs)` for string arrays; `reverse(xs)` for
  any array
- `copy(x)` -- an independent copy of an array, map, string,
  struct, or enum value. A struct or enum copy is a fresh aggregate,
  like assignment: field writes on the copy do not touch the
  original, but arrays and maps nested inside stay shared

Maps:

- `map_new() -> map[string,int]`, `map_set(m, key, v: int)`,
  `map_get(m, key) -> int`,
  `map_get_opt(m, key) -> Option[int]` -- `Some(value)` or
  `None`, never traps,
  `map_get_or(m, key, fallback: int) -> int`,
  `map_has(m, key) -> bool`, `map_remove(m, key) -> bool`,
  `map_len(m) -> int`, `map_keys(m) -> [string]`,
  `map_values(m) -> [int]` -- values in sorted-key order

Math:

- `abs(x)`, `min(a, b)`, `max(a, b)` -- int or float, matching
- `floor(x: float) -> float`, `ceil(x: float) -> float`,
  `round(x: float) -> float` -- half away from zero,
  `trunc(x: float) -> float`, `sqrt(x: float) -> float`
- `gcd(a: int, b: int) -> int`, `lcm(a: int, b: int) -> int`,
  `clamp(x, lo, hi)`, `signum(x) -> int`,
  `pow_int(base: int, exp: int) -> int`
- `to_int(x: float) -> int`, `to_float(n: int) -> float`
- `is_nan(x: float) -> bool`, `is_inf(x: float) -> bool`,
  `is_finite(x: float) -> bool`

Files, paths, environment, time:

- `read_file(path) -> string`, `write_file(path, data) -> bool`,
  `append_file(path, data) -> bool`,
  `write_bytes(path, xs: [int]) -> bool`,
  `append_bytes(path, xs: [int]) -> bool`,
  `read_bytes(path) -> [int]` -- `write_bytes` creates a new
  file exclusively (mode 0600) and is `false` when the path
  already exists; `append_bytes` is its `append_file`
  counterpart, creating the file when missing (mode 0666
  before umask) and appending otherwise, following symlinks.
  Both trap before touching the file when a byte is outside
  0..255, and both refuse `/dev/stdin` while `/dev/stdout`
  and `/dev/stderr` name the streams
- `file_exists(path) -> bool`, `is_file(path) -> bool`,
  `is_dir(path) -> bool`, `file_size(path) -> int`,
  `file_readable(path) -> bool`, `is_symlink(path) -> bool`,
  `file_mode(path) -> int`, `set_file_mode(path, mode) -> bool`,
  `list_dir(path) -> [string]`
- `mkdir(path) -> bool`, `mkdir_all(path) -> bool`,
  `remove_file(path) -> bool`, `remove_dir(path) -> bool`,
  `rename_file(from, to) -> bool`,
  `copy_file(from, to) -> bool`,
  `make_executable(path) -> bool`
- `symlink_create(target, path) -> bool` -- create a symbolic
  link at `path` holding `target` verbatim: the target need
  not exist (a dangling link is a success) and is never
  resolved or rewritten, so a relative target stays relative
  to the link's directory. `fifo_create(path) -> bool` --
  create a named pipe with mode 0666 (umask applies). Both
  are `false`, never a trap, when the path already exists
  (file, directory, link or fifo), the parent is missing or
  not writable, or either string is empty; neither replaces
  anything. Linux x86-64 native only: the
  other native targets reserve both names and reject them as
  outside their subset
- `path_join(a, b) -> string`, `path_dir(p) -> string`,
  `path_base(p) -> string`, `path_ext(p) -> string`,
  `path_stem(p) -> string`
- `umask_set(mask: int) -> int` -- set the process
  file-creation mask (0..511, i.e. 0777) and return the
  previous one, so a program can pin the mode of files and
  directories it creates instead of inheriting the caller's
  mask; a mask outside that range traps with exit 1 and
  leaves the mask unchanged. Linux x86-64 native only: the
  other native targets reject it as outside their subset
- `env_get(name) -> string`, `env_has(name) -> bool`,
  `env_set(name, value) -> bool`, `env_unset(name) -> bool`
- `cwd() -> string`, `chdir(path) -> bool`, `pid() -> int`
- `rlimit_get(name: string) -> int`,
  `rlimit_set(name: string, value: int) -> bool` -- the soft
  resource limit of this process, for shell-style programs
  that lower a limit before `proc_run` (children inherit
  it). Only four names are accepted: `"cpu"` (CPU seconds),
  `"fsize"` (largest file size in bytes), `"nofile"` (open
  file descriptors), and `"as"` (address space in bytes);
  any other name reads as -1 and sets as `false`.
  `rlimit_get` returns the soft limit, -1 when it is
  unlimited, and saturates a finite limit past the largest
  int at that largest int. `rlimit_set` changes only the
  soft limit: the hard limit is read back and passed
  through unchanged, so it can never be raised (or
  lowered) through this builtin, and a value past the hard
  limit is `false` with nothing changed. A value of -1
  asks for unlimited and succeeds only when the hard limit
  is already unlimited; a value below -1 is `false`.
  Lowering the soft limit and later raising it back up to
  the hard limit both work. Linux x86-64 only: the other
  targets reject both names as outside their subset.
- `proc_run(argv: [string], stdin_path: string,
  stdout_path: string, stderr_path: string, cwd: string,
  env: [string], timeout_ms: int, flags: int) -> int` -- run
  a child process directly, never through a shell, and wait
  for it. `argv[0]` containing `/` execs that path; otherwise
  it is searched in the child environment's `PATH` (empty
  elements skipped, no shell fallback). An empty `argv`
  returns 127. A redirect path of `""` inherits that stream;
  any other path is opened relative to the parent's working
  directory (`/dev/null` works as spelled), and identical
  stdout/stderr paths open once and share the file. `cwd`
  `""` inherits; a failed `chdir` is a start failure. `env`
  entries `K=V` override and bare `K` unsets, over the
  inherited environment (including `env_set`/`env_unset`
  changes) unless flag bit 0 makes the base empty; flag
  bit 1 appends stdout and bit 2 appends stderr instead of
  truncating. Flag bit 3 (stdout) and bit 4 (stderr) put
  that stream on the write end of a pipe whose read end
  the parent closes before the child starts, so the
  child's first write to it meets SIGPIPE or a broken-pipe
  error with no reader to deadlock against; the stream's
  path must be `""` and its append bit clear. On the
  POSIX targets the child starts with SIGPIPE and SIGXFSZ
  reset to their defaults
  (the parent's own ignore does not leak across `proc_run`),
  so a child that does not ignore SIGPIPE itself dies by
  it and `proc_run` returns 141, while an Ache child, which
  ignores SIGPIPE at startup, reports the failed write as
  usual; the parent is never killed by the child's pipe.
  Combining a closed-pipe bit with a path or append bit
  for the same stream returns -1 with no child started
  and nothing opened. Flag bit 5 runs the child on a
  fresh pseudo-terminal instead of the redirect files:
  the child always starts in its own session with the
  terminal as its controlling tty on stdin, stdout and
  stderr together (so `stderr_path` must be `""` and
  bits 2, 3 and 4 must be clear), at 80x24 with the
  fresh-pty defaults -- canonical input, ISIG, output
  post-processing (`\n` becomes `\r\n`) -- except that
  ECHO is cleared unless flag bit 6 keeps it. In this
  mode `stdin_path` is not the child's stdin but an
  input script: the file is read whole in the parent
  before the fork (at most 1 MiB; over that is -1 with
  no child started, and `""` feeds nothing) and its
  bytes are written to the terminal as the child reads,
  while everything the terminal outputs -- the child's
  stdout and stderr merged, plus echo when bit 6 is set
  -- is captured to `stdout_path` (append with bit 1)
  or to the parent's own stdout when `stdout_path` is
  `""`. The script is read before the capture file is
  opened, so a bad script does not truncate it. The
  terminal stays open after the script is fed, so the
  only EOF a reading child sees is the script's own
  Ctrl-D (which ends one `read_line` without poisoning
  later reads, as on a real terminal); a script byte
  like Ctrl-C is a real signal to the child's process
  group. If writing the capture fails, the group is
  killed and the result is -1 rather than leaving the
  child blocked on a terminal nobody drains. The
  timeout below applies as usual in this mode, with
  terminal output still captured through the grace
  period. Bit 6
  without bit 5, or setting any flag bit past 6,
  returns -1 with no child started and nothing opened.
  Bits 3, 4, 5 and 6 are Linux x86-64 native only:
  the other `proc_run` targets return -1
  for any flag bit past 2. `timeout_ms` 0 waits forever;
  otherwise the child runs in its own session and on expiry its process
  group gets SIGTERM, about a second of grace, then SIGKILL.
  Redirect paths are opened in the parent before the fork,
  so opening a fifo with no reader blocks there; the timeout
  covers only the child, not the open. Returns the exit code,
  128+signal, 124 on timeout, 127 for a not-found start
  failure, 126 for permission denied, and -1 for any other
  start failure (including over-cap argv/env: at most 1024
  entries and 1 MiB of strings each, counted with each
  string's terminating NUL, and no single string past 131071
  bytes; an inherited environment past 8192 entries is also
  a start failure unless flag bit 0 empties the base).
  Rejected while an arena mark is live, like `env_set`.
  Linux x86-64, Linux arm64, Android arm64, macOS
  arm64 and Windows x86-64: the other targets reject
  it as outside their subset. The macOS timeout clock is wall time
  (there is no raw monotonic clock syscall), so a clock
  step can shorten or lengthen a timeout there. On
  Windows the contract maps onto `CreateProcessA`: `argv[0]`
  containing `/`, `\`, or `:` is a direct path, otherwise
  the child `PATH` is searched with `;` separators and an
  extensionless candidate is retried with `.exe` appended
  (no `PATHEXT` search). The child sees the resolved
  candidate path as `argv[0]`, arguments are quoted with
  the MSVC rules, and strings cross as ANSI bytes in the
  system code page, so non-ASCII text outside that code
  page is not preserved. Environment names match ASCII
  case-insensitively. The environment block and the
  command line are each capped at about 32767 bytes
  (over-cap is -1), the exit code is the full 32-bit
  process exit code, `/dev/null` redirects open the `NUL`
  device, and a timeout terminates the child's job object
  (the whole process tree) and returns 124 with no
  SIGTERM grace period.
- `random_bytes(n: int) -> [int]` -- n bytes (0..1048576) from
  the operating system CSPRNG, fail-closed: a bad length traps
  with exit 1 and a randomness failure exits 2; there is no
  weaker fallback
- `now_ms() -> int`, `monotonic_ms() -> int`,
  `sleep_ms(n: int)`
- `peak_rss_bytes() -> int` -- this process's peak resident
  set size in bytes so far, a high-water mark: it never
  goes down when memory is freed, and it is not the
  current RSS. Linux x86-64 native only;
  the other native targets reject it as outside their
  subset
- `cpu_time_ms() -> int` -- user plus system CPU time
  this process has consumed, in whole milliseconds.
  Waited-for children (`proc_run`) are not counted.
  Same target coverage as `peak_rss_bytes`
- `send(c, v)`, `recv(c) -> Option[T]`, `close(c)` -- channel
  operations on a `chan[T]`; they block cooperatively on the
  async scheduler, `recv` yields `None` once the channel is
  closed and drained, and sending on or closing a closed
  channel traps

Memory (scoped arena):

- `arena_mark() -> int` -- take a mark; bind it directly:
  `let m = arena_mark()`. The value is opaque and differs
  between backends; do not depend on it.
- `arena_reset(m)` -- reclaim everything allocated since the
  mark. The mark must be the innermost live one and must be
  reset in the same block where it was bound.
- `arena_promote(s: string) -> string` -- copy a string into
  permanent storage a reset cannot reclaim. This is the one
  way a string outlives a reset; arrays, maps, and structs
  cannot be promoted.

Allocation is otherwise never freed, so a long-running loop
that allocates grows memory without bound. Marking and
resetting inside the loop body recycles each iteration's
allocations instead. The checker is conservative about
escapes: while a mark is live, a string, array, map, struct,
or enum value cannot be stored into a binding declared before
the mark, into a global, or into an older container (pushing
into an older array, or using a fresh string as a key in an
older map, is rejected), cannot be returned, and cannot be
captured by a lambda. Bindings declared after the mark are
dead after the reset and using one is rejected. Float
conversion (`parse_float`, `str_float`, printing a float) and
environment mutation (`env_set`, `env_unset`) and `proc_run` are also
rejected while a mark is live, because they grow runtime
state that outlives the call. Scalar values are
unaffected. If a program uses the arena anywhere, storing a
pointer-like value into a global or mutating a global
container is rejected everywhere unless the value is
`arena_promote(...)` -- that is what stops a callee from
escaping a region value into a global. These rules reject
some safe programs; that is deliberate, and `arena_promote`
is the escape hatch for strings.

```ache
fn main() {
    let mut keep = ""
    let mut total = 0
    let mut i = 0
    while i < 100 {
        let m = arena_mark()
        let buf = repeat("x", 4096)
        total += byte_at(buf, 4095)
        if i == 42 {
            keep = arena_promote("kept-" + str(i))
        }
        arena_reset(m)
        i += 1
    }
    print(keep)
    print(total)
}
```

```text
kept-42
12000
```

Failure behavior differs by builtin, and it matters:
`read_file` and `list_dir` trap with exit code 2 when the path
cannot be opened, while `write_file`, `append_file`,
`mkdir`, and friends return `false`. `env_get` of an unset
variable returns `""` (use `env_has` to distinguish), and
`index_of` returns -1 when the substring is absent.

A few of them in use:

```ache
fn main() {
    let mut words = split("pear,apple,fig", ",")
    sort_strings(words)
    print(join(words, " "))
    print(max(3, 7))
    print(abs(-5))
    print(sqrt(16.0))
    print(path_join("docs", "language.md"))
    print(path_ext("docs/language.md"))
    print(env_has("ACHE_DOCS_EXAMPLE_MISSING"))
}
```

```text
apple fig pear
7
5
4.0
docs/language.md
.md
0
```

## Standard library

The pure-Ache library files in `std/` are used by
concatenation: put the file's contents above
your own code in one `.ache` file (for example
`cat std/json.ache mine.ache > program.ache`). None of them
defines `main`. Each file's header documents its API and its
limits in detail; the short version:

- `std/json.ache` -- JSON parse and stringify. A parsed value is
  an int node handle into an arena; accessors read it back.
- `std/csv.ache` -- CSV parse and stringify (RFC 4180). A
  document is an int handle; rows and fields are read by index.
- `std/builder.ache` -- amortized string building, so assembling
  a large string stays linear instead of quadratic.
- `std/test.ache` -- assertions and a tiny test runner:
  `test_begin(name)` / `test_end()` bracket a test,
  `assert_true`, `assert_false`, `assert_eq_int`, `assert_eq_str`,
  `assert_eq_bool`, `assert_eq_float` and `assert_near_float`
  (expected first) record failures without aborting, and
  `return test_summary()` prints the counts and exits 0 or 1.
  Expecting a trap is impossible from inside the language; test
  trap behavior from outside by exit code and stderr.
- `std/args.ache` -- command-line flag parsing: register flags,
  positionals and a rest tail, `args_parse()` returns 0, 1 for
  `--help`, 3 for `--version`, or 2 with `args_error()` naming
  the problem, and `args_help()` builds the usage text. One
  parser per process; `args_reset()` starts over.
- `std/text.ache` -- text utilities beside the `pad_left`,
  `pad_right` and `count` builtins: `text_pad_center`,
  `text_wrap`, `text_title`, `text_dedupe_lines` and
  `text_count_overlapping`, all stateless string-to-string.
  Widths are bytes, not columns. Its `text_utf8_*` functions
  are the strict UTF-8 layer over the byte string:
  `text_utf8_valid`, `text_utf8_count` (-1 when invalid),
  `text_utf8_boundary`, `text_utf8_slice` by codepoint index,
  `text_utf8_byte_slice` by byte index without splitting a
  sequence, and `text_utf8_truncate` to a byte budget; the
  cutting functions trap on invalid UTF-8, so valid input
  always yields valid output. `text_parse_int_opt` returns a
  `TextIntOpt {ok, value}`: the recoverable parse that, unlike
  `parse_int_or`, distinguishes failure from a valid parse of
  the fallback value.
- `std/time.ache` -- civil dates, ISO 8601 and durations beside
  the `now_ms` builtin: proleptic Gregorian years 1..9999, epoch
  microseconds, UTC only, weekday Monday 0, `time_parse_iso`
  returning a struct, sign-magnitude duration formatting.
- `std/path.ache` -- lexical path work beside the `path_join`,
  `path_dir`, `path_base`, `path_ext` and `path_stem` builtins:
  `path_normalize`, `path_relative`, `path_is_absolute` and
  `path_with_ext`. Pure string operations; no filesystem, no
  symlink or current-directory lookup.
- `std/hash.ache` -- SHA-256 (`hash_sha256`, hex digest), legacy
  SHA-1 for interoperability only, `hash_crc32`, FNV-1/1a in 32
  and 64 bits, and strict hex/base64 codecs
  (`hash_hex_encode`, `hash_base64_decode`, URL-safe variants).
  Byte-string input, so no NUL bytes; decoders trap on invalid
  input and on a result that would contain NUL.
- `std/crypto.ache` -- unaudited cryptography, experimental:
  ChaCha20-Poly1305 AEAD (`crypto_chacha20poly1305_encrypt` /
  `crypto_chacha20poly1305_decrypt`, explicit nonce), the
  misuse-resistant `crypto_seal` / `crypto_open` pair (random
  24-byte nonce, XChaCha20-Poly1305, no nonce parameter),
  `crypto_generate_key`, HMAC-SHA256, HKDF-SHA256, byte-array
  SHA-256, and best-effort constant-time `crypto_equal`. Binary
  data is `[int]` byte arrays; authentication failure traps with
  one generic message. No password-based encryption, signatures,
  replay protection, or side-channel guarantee; the file header
  states the limits.
- `std/regex.ache` -- regular expressions compiled to a Thompson
  NFA and run with a Pike VM, so matching is linear-time with no
  backtracking blow-up: `regex_compile`, `regex_search`,
  `regex_match`, `regex_fullmatch`, `regex_group`,
  `regex_find_all` and `regex_replace`, with Python `re`
  leftmost-first semantics on byte strings, including
  lookahead, fixed-width lookbehind and offset search
  (`regex_search_from`). One compiled pattern at a time;
  no backreferences.
- `std/collections.ache` -- deques, heaps, disjoint-set union, an
  LRU cache and bitsets behind int handles, so many can be live
  at once: `deque_int_new` / `deque_str_new` (bounded or not),
  `heap_new` and `heap_new_pq` (equal priorities pop FIFO),
  `dsu_new` / `dsu_union`, `lru_new` / `lru_get` / `lru_put`
  (string to int), and `bitset_new` with word-parallel
  `bitset_and` / `bitset_or` / `bitset_xor`. Semantics follow
  Python's `collections.deque`, `heapq`, `OrderedDict` and int
  bitsets where those exist; `collections_reset()` invalidates
  every handle.
- `std/encoding.ache` -- hex, base64 (standard, URL-safe and
  unpadded), RFC 3986 percent and form encoding, strict UTF-8
  validation / counting / codepoint access, and LEB128 varints
  with zigzag (`enc_hex_decode`, `enc_base64url_decode_nopad`,
  `enc_url_encode`, `enc_form_decode`, `enc_utf8_valid`,
  `enc_utf8_count`, `enc_varint_encode`, `enc_svarint_decode`).
  Beside the trapping codecs in `std/hash.ache`, these decoders
  return errors as values -- an `EncResult` with the message and
  byte offset -- for untrusted input. Canonical-form strict:
  base64 trailing bits, bare `%` and non-canonical varints are
  errors; a result that would contain NUL is an error, so
  varint 0 is unrepresentable.

- `std/math.ache` -- transcendental and special functions beside
  the `abs` / `min` / `max` / `floor` / `ceil` / `sqrt` builtins:
  `math_exp` / `math_log` / `math_pow`, trig and inverse trig,
  hyperbolics, `math_gamma` / `math_lgamma`, `math_erf` /
  `math_erfc`, `math_hypot`, `math_cbrt`, `math_fmod` and
  constants as functions (`math_pi()`, `math_e()`). Stateless
  and reentrant. Semantics are IEEE/C style where Python's
  `math` raises: a domain error is a value, so `math_log(0.0)`
  is `-inf` and `math_log(-1.0)` is NaN, never a trap. Accurate
  to a few ulp on ordinary arguments, and trig range reduction
  stays exact for huge arguments (Payne-Hanek in integer
  limbs), as the header states.

- `std/fs.ache` -- filesystem and process helpers beside the
  `read_file` / `write_file` / `mkdir` / `list_dir` builtins:
  `fs_ensure_dir` (mkdir -p), `fs_write_atomic`, `fs_copy_text`,
  `fs_move`, `fs_walk` / `fs_find_ext` / `fs_dir_size`,
  `fs_glob`, `fs_join_under`, `fs_expand_user`, and
  `fs_env_int_or` / `fs_env_bool_or` style fallbacks. Stateless,
  errors as values: filesystem failure is `false`, `""` or the
  caller's fallback, never a trap. Listings are newline-joined
  strings, probes follow symlinks, and there is deliberately no
  recursive delete, because without an lstat builtin it would
  delete through a symlinked directory.

- `std/url.ache` -- URL splitting, building, joining,
  percent-encoding and query strings: `url_split` /
  `url_unsplit` into a `UrlParts` struct, `url_join` relative
  resolution, netloc accessors (`url_hostname`, `url_port`,
  `url_username`), `url_quote` / `url_unquote` with per-component
  safe sets, and ordered query accessors (`url_query_get`,
  `url_query_set`, and `url_query_pairs` for a linear walk of
  a whole query; per-index accessors rescan each call). Stateless, errors as values. Semantics follow
  Python's `urllib.parse`, quirks included; the deliberate
  divergences are strict percent-decoding (a bare `%` is an
  error), query blanks kept, and an invalid port reported as -2
  instead of raising. No IDNA: a non-ASCII host passes through
  raw, as in Python.

- `std/http.ache` -- HTTP/1.x message heads, headers, chunked
  bodies and message building: `http_parse_request` /
  `http_parse_response` into an `HttpHead` struct with the
  headers as one normalized block, `http_header_get` /
  `http_header_set` accessors and editors, `http_header_pairs`
  for a linear walk of a whole block (per-index accessors
  rescan each call), `http_framing` /
  `http_content_length` / `http_keep_alive` body framing,
  `http_decode_chunked` / `http_encode_chunked`,
  `http_build_request` / `http_build_response`,
  `http_status_text`, and content-type and cookie helpers.
  Stateless, errors as values, parse and build only -- there
  is no socket builtin, so moving bytes is the caller's job.
  Semantics follow RFC 9112 and RFC 9110, checked against
  Python's `http.client`; the parser is deliberately stricter
  than Python's where leniency is a smuggling risk (no
  obs-fold, no whitespace before a header colon, no
  Content-Length beside Transfer-Encoding), and the builders
  reject CR/LF injection instead of emitting it.

```ache-std-json
fn main() {
    let root = json_parse("{\"name\": \"ache\", \"n\": 42}")
    print(json_string(root) == "")
    print(json_string(json_get(root, "name")))
    print(json_int(json_get(root, "n")))
    print(json_stringify(root))
    let bad = json_parse("{oops")
    print(bad)
    print(json_error_offset())
}
```

```text
1
ache
42
{"name":"ache","n":42}
-1
1
```

```ache-std-csv
fn main() {
    let doc = csv_parse("name,score\nache,42\nblood,7\n")
    print(csv_rows(doc))
    print(csv_field(doc, 1, 0))
    print(csv_field(doc, 1, 1))
    print(csv_cols(doc, 0))
}
```

```text
3
ache
42
2
```

```ache-std-builder
fn main() {
    let b = builder_new()
    let mut i = 0
    while i < 5 {
        builder_append(b, "ache ")
        builder_append_int(b, i)
        builder_append(b, "; ")
        i += 1
    }
    print(builder_len(b))
    print(builder_build(b))
}
```

```text
40
ache 0; ache 1; ache 2; ache 3; ache 4; 
```

```ache-std-test
fn main() -> int {
    test_begin("addition")
    assert_eq_int(4, 2 + 2)
    assert_near_float(0.3, 0.1 + 0.2, 0.000001)
    test_end()
    return test_summary()
}
```

```text
test summary: 1 tests (1 passed, 0 failed), 2 assertions (2 passed, 0 failed)
```

```ache-std-args
fn main() -> int {
    args_prog("demo", "demo program")
    args_flag("verbose", "v", "more output")
    args_string("output", "o", "out.txt", "write to FILE")
    args_rest("files", "input files")
    let rc = args_parse()
    if rc != 0 {
        eprint(args_error())
        return 2
    }
    print(args_get_flag("verbose"))
    print(args_get_string("output"))
    print(args_rest_count())
    print(args_usage())
    return 0
}
```

```text
0
out.txt
0
usage: demo [--verbose] [--output OUTPUT] [files...]
```

```ache-std-text
fn main() {
    print(text_pad_center("ache", 10, "*"))
    print(text_wrap("a language with a story to tell", 12))
    print(text_title("hello ache world"))
    print(text_dedupe_lines("a\nb\na\n"))
    print(text_count_overlapping("aaa", "aa"))
}
```

```text
***ache***
a language
with a story
to tell
Hello Ache World
a
b

2
```

```ache-std-time
fn main() {
    let p = time_parse_iso("2027-01-01T00:30:00+14:00")
    print(p.ok)
    print(time_format_iso(p.micros))
    print(time_weekday(2027, 1, 1))
    print(time_format_duration(90061))
}
```

```text
1
2026-12-31T10:30:00Z
4
1d1h1m1s
```

```ache-std-path
fn main() {
    print(path_normalize("a/b/../c"))
    print(path_relative("a/b", "a/c"))
    print(path_with_ext("docs/language.md", "txt"))
    print(path_is_absolute("/a"))
}
```

```text
a/c
../b
docs/language.txt
1
```

```ache-std-hash
fn main() {
    print(hash_sha256("ache"))
    print(hash_crc32("123456789"))
    print(hash_base64_encode("hello"))
    print(hash_hex_decode("61636865"))
}
```

```text
8f7111e5e2ef50b5711db6b1c556f45ec59db01e1ae0900ad1d2104b95bb30d2
3421780262
aGVsbG8=
ache
```

```ache-std-regex
fn main() {
    print(regex_compile("([a-z]+)@([a-z]+)"))
    print(regex_search("mail bob@example please"))
    print(regex_group(1))
    print(regex_group(2))
    print(regex_compile("[0-9]+"))
    print(regex_find_all("a1b22c333"))
    print(regex_replace("a1b22", "#"))
}
```

```text
1
1
bob
example
1
3
a#b#
```

```ache-std-collections
fn main() {
    let d = deque_int_new(3)
    deque_int_append(d, 1)
    deque_int_appendleft(d, 0)
    deque_int_append(d, 2)
    deque_int_append(d, 3)
    print(deque_int_get(d, 0))
    print(deque_int_pop(d))
    let pq = heap_new_pq()
    heap_pq_push(pq, 2, "later")
    heap_pq_push(pq, 1, "first")
    print(heap_pq_pop(pq).item)
    let cache = lru_new(2)
    lru_put(cache, "a", 1)
    print(lru_get(cache, "a").value)
    let bs = bitset_new()
    bitset_set_bit(bs, 64)
    bitset_set_bit(bs, 3)
    print(bitset_count(bs))
    print(bitset_first(bs))
}
```

```text
1
3
first
1
2
3
```

```ache-std-encoding
fn main() {
    print(enc_base64url_encode_nopad("hello?"))
    print(enc_url_encode("a b+c/d"))
    print(enc_form_decode("a+b%2Bc").value)
    print(enc_utf8_count("héllo").value)
    print(enc_hex_encode(enc_varint_encode(300).value))
    let bad = enc_base64_decode("aGVsbG9=")
    print(bad.ok)
    print(bad.offset)
}
```

```text
aGVsbG8_
a%20b%2Bc%2Fd
a b+c
5
ac02
0
6
```

```ache-std-math
fn main() {
    print(math_sin(math_pi() / 2.0))
    print(math_log(math_e()))
    print(math_gamma(5.0))
    print(math_hypot(3.0, 4.0))
    print(math_pow(2.0, 10.0))
    print(math_cbrt(-8.0))
    print(math_log(0.0))
}
```

```text
1.0
1.0
24.0
5.0
1024.0
-2.0
-inf
```

```ache-std-fs
fn main() {
    print(fs_write_lines("ache-fs-snippet.txt", "one\ntwo"))
    print(fs_count_lines(read_file("ache-fs-snippet.txt")))
    print(fs_append_line("ache-fs-snippet.txt", "three"))
    print(fs_kind("ache-fs-snippet.txt"))
    print(fs_read_or("ache-fs-snippet-missing.txt", "fallback"))
    print(remove_file("ache-fs-snippet.txt"))
    print(fs_kind("ache-fs-snippet.txt"))
}
```

```text
1
2
1
file
fallback
1
missing
```

```ache-std-url
fn main() {
    let p = url_split("https://user:secret@EXAMPLE.com:8443/a/b?x=1&y=two+words#top")
    print(p.scheme)
    print(url_hostname(p.netloc))
    print(url_port(p.netloc))
    print(url_query_get(p.query, "y").value)
    print(url_join("https://example.com/a/b/c", "../d"))
    print(url_redacted("https://user:secret@example.com/"))
}
```

```text
https
example.com
8443
two words
https://example.com/a/d
https://user:***@example.com/
```

```ache-std-http
fn main() {
    let r = http_parse_request("GET /a?b=1 HTTP/1.1\r\nHost: example.com\r\nAccept: text/html\r\n\r\n")
    print(r.method)
    print(r.target)
    print(http_header_get(r.headers, "host").value)
    print(http_framing(r.headers))
    let c = http_decode_chunked("4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n")
    print(c.body)
    print(http_status_text(404))
    let b = http_build_response(200, "", "", "Content-Length: 2", "hi")
    print(b.ok)
}
```

```text
GET
/a?b=1
example.com
none
Wikipedia
Not Found
1
```

Handles in the json, csv and builder libraries are bare ints into
append-only arenas: old handles stay valid after later parses, and
a `json_reset()` / `csv_reset()` / `builder_reset()` /
`collections_reset()` invalidates every handle. The headers state the honest limits (for JSON:
int64 integers, no `\u0000`, nesting capped at 512; for CSV:
stricter than Python's reader about stray quotes; for the
builder: nothing is ever freed).

## Errors and exit codes

- Source errors are caught by `ache check` (and by `ache build`
  before it writes anything): `error <line>:<col>: <message>` on
  stderr, exit code 1, nothing on stdout.
- Usage and IO errors (unknown command, wrong argument count,
  unreadable file) exit with code 2.
- Runtime traps (division by zero, index out of bounds, missing
  map key, `chr(0)`) print a message on stderr
  and exit with code 1.
- A program's exit code is `main`'s return value when `main`
  declares `-> int`, otherwise 0; `exit(code)` exits
  immediately with that code. A failed write to stdout at exit
  turns the code into 2.

## Current limits, honestly

- Modules are `use "file.ache" as alias` with `pub` exports.
  `tools/ache-pkg` manages path/git dependencies (vendored,
  hash-pinned in `ache.lock`); there is no registry and there
  are no install scripts.
- No optional chaining (`?.` is rejected).
- Arrays are `[int]`, `[string]`, `[float]`, and `[bool]`
  only (no nested or struct-element arrays). Maps are
  string-to-int only. Enum variants take at most one payload,
  which may be a scalar or a scalar-element array.
  `Option[T]` and `Result[T,E]` payloads are likewise scalars
  or scalar-element arrays (`Result[[int],string]`); nested
  `Option`, struct, and map payloads are refused, and an
  `Option`/`Result` cannot be a struct field or an enum
  payload.
- Nothing is freed except by `arena_reset`: strings, arrays,
  and arena contents otherwise live until the process exits.
  Long-running loops that allocate grow memory unless they
  mark and reset per iteration (see the scoped-arena rules
  under Builtins). There is no garbage collector, no generic
  promote for containers, and no `region {}` syntax yet.
- `ache build` is the supported path: it writes a native
  executable and never invokes a C toolchain. The compiler
  rebuilds itself byte-for-byte from the Ache sources.
- The `.acheb` module format (see `FORMAT.md`) is a checked
  binary form of one source file, not a linking format; its
  checksums detect corruption, they are not a trust mechanism.
