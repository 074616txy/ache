# The Ache language

Ache is statically typed and single-file. There are no modules, closures,
generics, or Option/Result types yet; syntax for some of them (`use`,
lambdas, `?`, `?.`, `nil`) is parsed but rejected by the checker with a
directed error. This document describes what compiles today.

## Programs

A program is a sequence of function, struct, and enum declarations and
global variables. Exactly one `fn main()` with no parameters and a
`void` or `int` return is required; an `int` return value becomes the
exit code. Command-line arguments are read with `arg_count()` and
`arg(i)`, where `arg(0)` is the program name.

```ache
let mut counter = 0

fn bump() -> int {
    counter += 1
    return counter
}

fn main() {
    print(bump())
    print(bump())
}
```

Globals initialize in source order when `main` starts, and an
initializer may only reference globals declared above it. Functions may
be called before their declaration and may recurse.

## Types

Annotatable types are `int` (64-bit), `float` (double), `bool`,
`string`, and user-declared structs and enums. Arrays and maps exist
but have no type names, so they cannot appear in parameter, return, or
field annotations — pass them through globals instead:

- int arrays and string arrays, from literals like `[1, 2, 3]` or
  `["a", "b"]` (elements must be all `int` or all `string`; `[]` is an
  int array),
- maps from `string` to `int`, created with `map_new()`.

`let` variables are never annotated; their type is inferred from the
initializer. Function parameters must be annotated. Omitting `-> T`
means the function returns nothing.

```ache
struct Point { x: int, y: int }

enum Shape {
    Circle(float),
    Square(float),
    Point
}
```

Structs are constructed positionally (`Point(3, 4)`) and copied by
value. Enum variants carry at most one scalar payload and are written
`Shape.Circle(2.0)` or `Shape.Point`. Arrays and maps are references:
aliasing shares the same storage.

## Variables and scope

`let x = 1` is immutable; `let mut x = 1` may be reassigned. There is no
`const` — immutability is the default. Parameters and loop variables
are immutable. Blocks introduce scope, and shadowing is allowed,
including redeclaring a name in the same block. Built-in function names
are reserved and cannot be used as variable, parameter, function, or
type names.

## Control flow

```ache
if n < 2 {
    return n
} else if n == 2 {
    return 1
} else {
    return fib(n - 1) + fib(n - 2)
}

while i <= 100 {
    total += i
    i += 1
}

for i in 0..10 {          // range, end exclusive
    print(i)
}
for word in words {       // array elements, by value
    print(word)
}
```

Conditions must be `bool`. `break` and `continue` work in loops. A
range's bounds and an array's length are snapshotted when the loop
starts. Semicolons are optional; comments are `//` line comments.

`match` is an expression and must be exhaustive:

```ache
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
```

Patterns are literals, `_` (which must come last), and enum variants
with an optional payload binding. All arms must produce the same type.

## Operators

From tightest to loosest: calls/indexing/fields, unary `- ! ~`,
`* / %`, `+ -`, `<< >>`, `..` (ranges, only in `for`), `< > <= >=`,
`== !=`, `&`, `^`, `|`, `&&`, `||`, and assignment. Assignment is an
expression and right-associative; compound assignment `+= -= *= /= %=`
is supported (`+=` also concatenates strings; `%=` is int-only).
Bitwise compound assignment (`&=`, …) does not exist yet.

Notes:

- `+` concatenates two strings; there is no string interpolation and
  no mixed string/number `+`. Convert with `str()` / `str_float()`.
- Mixed `int`/`float` arithmetic promotes to `float`; `==` requires
  both sides to have the same type. Strings compare by content; enums
  compare by variant and payload; structs, arrays, and maps do not
  compare.
- Integer `+ - *`, unary `-`, and `<<` wrap modulo 2^64. Integer
  division truncates toward zero.
- Literals: decimal or `0x` hex ints (underscores allowed, at most
  `9223372036854775807`), floats like `1.5` or `1e6`, strings with
  escapes `\n \t \r \\ \"` only, `true` / `false`.

## Strings

Strings are immutable byte strings: `len` counts bytes, indexing a
string with `s[i]` is rejected (use `byte_at` and `slice`), and a
string cannot contain a NUL byte. UTF-8 passes through unchanged;
case conversion and trimming are ASCII/byte based. Strings, arrays,
and maps are never freed — memory grows monotonically, which suits
short-lived tools.

## Errors: traps, not exceptions

Runtime errors print one line to stderr and exit with code 1: integer
division by zero (`division by zero`), `INT64_MIN / -1`
(`division overflow`), shift counts outside 0..63, array index out of
bounds, `map_get` on a missing key, `pop` from an empty array, reading
a missing file with `read_file`, and similar. Float division by zero
produces `inf`. File-writing and probing built-ins instead return
`bool`/`false` on failure (`write_file`, `mkdir`, `file_exists`, …),
and `parse_float` returns `nan` for invalid input while `parse_int`
traps. The table below marks each case.

## Output

`print(x)` takes one `int`, `float`, `bool`, or `string` and adds a
newline. Bools print as `1`/`0`; floats print with C's `%g` (so `12.0`
prints as `12`). For exact float text use `print(str_float(x))`, which
produces the shortest round-trip form. `eprint` is the same on stderr.
If writing stdout fails, the program exits with code 2.

## Built-in functions

Signatures use `int[]`, `string[]`, and `map` descriptively — those
types cannot be written in annotations. Functions marked † mutate
their first argument, which must be rooted in a `mut` variable.

### Output, arguments, environment, time

| Function | Signature | Behavior |
|---|---|---|
| `print` | `(scalar) -> void` | Print one int/float/bool/string plus newline |
| `eprint` | `(scalar) -> void` | Same, to stderr |
| `arg_count` | `() -> int` | Argument count, including program name |
| `arg` | `(int) -> string` | Argument by index; out of range traps |
| `env_has` | `(string) -> bool` | Environment variable exists |
| `env_get` | `(string) -> string` | Environment variable, or `""` if absent |
| `exit` | `(int) -> void` | Exit the process with the given code |
| `now_ms` | `() -> int` | Wall-clock epoch milliseconds |
| `monotonic_ms` | `() -> int` | Monotonic clock milliseconds |
| `sleep_ms` | `(int) -> void` | Sleep; negative duration traps |

### Numbers

| Function | Signature | Behavior |
|---|---|---|
| `abs` | `(int) -> int`, `(float) -> float` | Absolute value; `abs(INT64_MIN)` traps |
| `min` / `max` | `(number, number) -> same` | Smaller/larger; float `nan` propagates |
| `floor` / `ceil` | `(float) -> float` | Round down/up; nan/inf pass through |
| `sqrt` | `(float) -> float` | Square root; negative gives nan |
| `is_nan` / `is_inf` / `is_finite` | `(float) -> bool` | Float classification |
| `str` | `(int) -> string` | Decimal text |
| `str_float` | `(float) -> string` | Shortest round-trip text |
| `parse_int` | `(string) -> int` | Parse; invalid or out-of-range input traps |
| `parse_float` | `(string) -> float` | Parse; invalid input gives nan |
| `chr` | `(int) -> string` | One-byte string; argument must be 1..255 |
| `is_digit` / `is_alpha` / `is_space` | `(int) -> bool` | ASCII byte classes |

### Strings

| Function | Signature | Behavior |
|---|---|---|
| `len` | `(string \| array) -> int` | Byte count / element count (not maps) |
| `byte_at` | `(string, int) -> int` | Byte 0..255; out of range traps |
| `slice` | `(string, int, int) -> string` | Byte slice `[a, b)`; out of range traps |
| `starts_with` / `ends_with` / `contains` | `(string, string) -> bool` | Affix/substring tests |
| `index_of` | `(string, string) -> int` | First index or -1; empty needle gives 0 |
| `index_of_from` | `(string, string, int) -> int` | Search from an offset; offset out of range traps |
| `last_index_of` | `(string, string) -> int` | Last index or -1; empty needle gives len |
| `count` | `(string, string) -> int` | Non-overlapping occurrences; empty needle gives len+1 |
| `replace` | `(string, string, string) -> string` | Replace all; empty needle is a no-op |
| `repeat` | `(string, int) -> string` | Repeat; count <= 0 gives `""` |
| `split` | `(string, string) -> string[]` | Split; empty source gives an empty array |
| `fields` | `(string) -> string[]` | Split on whitespace runs |
| `join` | `(string[], string) -> string` | Join with a separator |
| `trim` | `(string) -> string` | Trim whitespace both ends |
| `trim_chars` | `(string, string) -> string` | Trim bytes in the cutset both ends |
| `upper` / `lower` | `(string) -> string` | ASCII case conversion |
| `pad_left` / `pad_right` | `(string, int, string) -> string` | Pad to a byte width, cycling the pad |
| `to_bytes` | `(string) -> int[]` | Bytes as ints |
| `from_bytes` | `(int[]) -> string` | Inverse; elements must be 1..255 |

### Arrays and maps

| Function | Signature | Behavior |
|---|---|---|
| `push` † | `(array, element) -> void` | Append |
| `pop` † | `(array) -> element` | Remove and return last; empty traps |
| `insert` † | `(array, int, element) -> void` | Insert at index; index == len appends |
| `remove_at` † | `(array, int) -> element` | Remove and return element at index |
| `swap` † | `(array, int, int) -> void` | Exchange two elements |
| `reverse` † | `(array) -> void` | Reverse in place |
| `sort` † | `(int[]) -> void` | Ascending, in place |
| `sort_strings` † | `(string[]) -> void` | Byte-order ascending, in place |
| `clear` † | `(array) -> void` | Remove all elements |
| `truncate` † | `(array, int) -> void` | Shorten to length n; out of range traps |
| `map_new` | `() -> map` | New empty string→int map |
| `map_set` † | `(map, string, int) -> void` | Set or overwrite a key |
| `map_get` | `(map, string) -> int` | Value; missing key traps (probe with `map_has`) |
| `map_has` | `(map, string) -> bool` | Key exists |
| `map_len` | `(map) -> int` | Number of keys |
| `map_keys` | `(map) -> string[]` | Keys in byte order |

### Files and paths

| Function | Signature | Behavior |
|---|---|---|
| `read_file` | `(string) -> string` | Whole file; missing/unreadable/NUL-containing traps |
| `write_file` | `(string, string) -> bool` | Overwrite; false on failure |
| `append_file` | `(string, string) -> bool` | Append; false on failure |
| `write_bytes` | `(string, int[]) -> bool` | Write bytes 0..255 (the way to write NULs) |
| `read_line` | `() -> string` | One stdin line including its newline; `""` at EOF |
| `read_stdin` | `() -> string` | All of stdin; NUL input traps |
| `file_exists` | `(string) -> bool` | Any entry exists (follows symlinks) |
| `is_file` / `is_dir` | `(string) -> bool` | Regular file / directory |
| `file_size` | `(string) -> int` | Byte size, or -1 if not a regular file |
| `list_dir` | `(string) -> string[]` | Entry names in byte order; unreadable traps |
| `mkdir` | `(string) -> bool` | Create one directory level |
| `remove_file` | `(string) -> bool` | Unlink a file or symlink, not a directory |
| `rename_file` | `(string, string) -> bool` | Move a file; no cross-filesystem fallback |
| `make_executable` | `(string) -> bool` | Add execute permission bits |
| `path_join` | `(string, string) -> string` | Join with `/`; absolute second path wins |
| `path_dir` / `path_base` | `(string) -> string` | Directory part / final component |
| `path_ext` / `path_stem` | `(string) -> string` | Extension (with dot) / name without extension |
