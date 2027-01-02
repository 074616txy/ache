# Ache MCP server manual

The Ache MCP server is how agents work with Ache. It speaks the
Model Context Protocol over stdio (JSON-RPC 2.0, protocol version
`2024-11-05`) and exposes ten tools: library conversion, checking,
building, sandboxed running, formatting, diagnostics, reference
queries, differential testing, and footprint estimation.

Conversion is **MCP-only by design**. There is no user-facing
converter CLI. An agent converts a dependency, reads the
diagnostics, verifies the result differentially, and integrates it —
all through these tools.

## Quick start

Requirements: Python 3.9+. The server uses the checked-in
stage0 compiler `bootstrap/ache-linux-x86_64`; set
`ACHE_SEED=/path/to/ache` to use another compiler binary.
C conversion still needs `cc` to compile the original C
program for differential testing.

Run it directly (for debugging):

```sh
python3 tools/ache-mcp/server.py
```

It reads newline-delimited JSON-RPC on stdin and writes responses
on stdout. Nothing else is printed to stdout; the server is safe to
wire into any MCP client.

### Client configuration

Most MCP clients take a JSON config with an `mcpServers` object.
Adjust the path to your checkout:

```json
{
  "mcpServers": {
    "ache": {
      "command": "python3",
      "args": ["/path/to/ache/tools/ache-mcp/server.py"]
    }
  }
}
```

Claude Code (`.mcp.json` in the project root, or user config):

```json
{
  "mcpServers": {
    "ache": {
      "command": "python3",
      "args": ["/path/to/ache/tools/ache-mcp/server.py"],
      "env": { "ACHE_SEED": "/path/to/ache/bootstrap/ache-linux-x86_64" }
    }
  }
}
```

Cursor (`.cursor/mcp.json`) and Windsurf
(`~/.codeium/windsurf/mcp_config.json`) use the same `mcpServers`
shape. VS Code (`.vscode/mcp.json`) uses a `servers` key instead:

```json
{
  "servers": {
    "ache": {
      "type": "stdio",
      "command": "python3",
      "args": ["/path/to/ache/tools/ache-mcp/server.py"]
    }
  }
}
```

Any other MCP client: launch the command above as a stdio server.
No network, no API key, no account.

### Handshake

Standard MCP: send `initialize`, then the
`notifications/initialized` notification, then `tools/list` /
`tools/call`. `ping` is answered. Unknown methods return JSON-RPC
error `-32601`; unknown tools `-32602`. Tool results are a single
text content block containing a JSON object; parse it.

```json
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"my-agent","version":"1.0"}}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/list"}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"convert_library","arguments":{"language":"python","code":"def add(a: int, b: int) -> int:\n    return a + b\n"}}}
```

## The conversion contract

`convert_library` either returns Ache code that passes
`check_ache`, or refuses. Python and JavaScript libraries need
a driver: a `main` (Python: an `if __name__ == "__main__":`
block or a top-level driver the converter turns into `main`;
JavaScript: top-level driver code). Without one the result is
`ok: false` with code `converted-code-fails-check` and the
converted code still present in `ache_code` for inspection.
Go, Rust and C libraries gain an empty `fn main()` instead.
A refusal proper carries per-line diagnostics and
`ache_code: null`. It never
guesses and never emits silently-wrong code. A refusal is a
successful, useful answer: it tells the agent exactly which line
and construct to rewrite, inline, or annotate, after which
conversion can be retried.

Converted code preserves Python semantics where they differ from
Ache's defaults:

| Python | Ache default | Converted |
|---|---|---|
| `-7 // 2 == -4` (floor) | `-7 / 2 == -3` (truncate) | `py_floordiv` helper |
| `-7 % 2 == 1` (sign of divisor) | `-7 % 2 == -1` | `py_mod` helper |
| `7 / 2 == 3.5` (always float) | `7 / 2 == 3` | `(7 * 1.0 / 2)` |
| `print(True)` → `True` | `print(true)` → `1` | `py_bool_str` helper |
| `int(-2.7) == -2` (truncate) | `floor(-2.7) == -3` | `py_trunc` helper |
| `"ab" * 3` | no string repeat operator | `repeat("ab", 3)` |
| parameters reassignable | parameters immutable | `let mut x = x` shadow |

Helpers are emitted only when used, at the top of the converted
file, with `py_` names.

JavaScript semantics are preserved the same way, with `js_`
helpers:

| JavaScript | Ache default | Converted |
|---|---|---|
| `console.log(3.0)` → `3`, `1e20` plain, `1e-7` exponent | `str_float` is Python-style (`3.0`, `1e+20`, `1e-07`) | `js_num_str` (full ECMAScript Number::toString reformatting) |
| `console.log(true)` → `true` | `print(true)` → `1` | `js_bool_str` |
| `7 / 2 == 3.5` (always float) | `7 / 2 == 3` | `(7 * 1.0 / 2)` |
| `-7 % 2 == -1` (truncating) | same | direct `%` (int only) |
| `Math.round(-2.5) == -2` (half toward +∞) | no round builtin | `floor(x + 0.5)` |
| `"a" + 1 == "a1"` (coercion) | type error | explicit `str()`/`js_num_str()` conversion |
| `parseInt("42px") == 42` (partial parse) | `parse_int` is strict | `js_parse_int` helper (traps instead of `NaN`) |
| `"abc".slice(1, -1) == "b"` (negative/clamped) | `slice` traps out of bounds | `js_slice` / `js_substring` helpers |
| `"banana".replace("na", "NA")` (first only) | `replace` replaces all | `js_replace_first` helper |
| top-level statements run in order | needs `fn main()` | top-level statements become `main`; declarations stay outside |

### What converts today (Python)

Functions and module structure:

- Top-level `def` with scalar parameters/returns
  (`int`, `float`, `str`, `bool`) and read-only
  `list[int]`/`list[str]` parameters (mutation refused).
- Recursion, calls between converted functions.
- `if __name__ == "__main__":` becomes `fn main()`.
- Module-level assignments become globals.
- Simple classes (no inheritance): `__init__` assigning
  `self.field = param` becomes a struct; methods become
  `Class_method(self, ...)` functions; `obj.method()` and
  `obj.field` rewrite accordingly.
- Docstrings are dropped.

Statements: assignment, annotated assignment, augmented assignment
(including `d[k] += v`, `xs[i] += v`, `obj.f += v`), `if/elif/else`,
`while`, `for` over `range(...)` (1–3 args), lists, strings,
`dict.keys()`, `return`, `break`, `continue`, `pass`, expression
statements.

Expressions: arithmetic (`+ - * / // % ** ` with small literal
exponent, `<< >> & | ^ ~`), comparisons including chains
(`a < b < c`) and `in` / `not in` for strings and dicts, `and` /
`or` / `not` with Python truthiness where the type is provable,
indexing, string slicing, list literals, dict literals (at
assignment), f-strings without format specs, conditional
expressions are refused (rewrite as if/else).

Builtins and methods: `print` (single argument), `len`, `str`,
`int`, `float`, `abs`, `min`/`max` (two args), `chr`, `ord`;
`.append`, `.pop()`, `.get(k, default)` (lowered to
`map_get_or`, default evaluated eagerly as in Python;
`.get(k)` without a default is refused, since it returns
`None` on a miss), `.keys()`, `.split()` / `.split(sep)` (variable initializer only, empty-receiver fixup),
`.join`, `.upper`, `.lower`, `.strip`, `.startswith`, `.endswith`,
`.replace`, `.find`, `.count`, `.sort()`.

Type inference: annotations win. Without them, the converter uses
defaults, literal comparisons, and arithmetic evidence; if a
parameter or return type is still ambiguous (the classic
`def double(x): return x * 2`), it refuses with
`ambiguous-type` and tells you to annotate. It never defaults a
parameter type, because that would silently narrow the caller's
contract.

### What converts today (JavaScript)

`language: "javascript"` (alias `"js"`). Differential testing runs
the original under `node --jitless` (must be on `PATH`, or set
`ACHE_NODE`; missing node returns a `runtime-unavailable`
diagnostic); conversion itself needs no Node.

Functions and module structure:

- Top-level `function` declarations (hoisting respected: calls may
  precede definitions). No annotations exist in JS, so parameter
  and return types are inferred from evidence (below).
- Top-level `let`/`const` become globals; other top-level
  statements become `fn main()` in source order. Using a global
  before its declaration (temporal dead zone) is refused.
- `const` bindings cannot be reassigned (refused at conversion);
  `const` arrays may still be mutated element-wise, as in JS.

Statements: `let`/`const` (multiple declarators), assignment and
`+= -= *= /= %=` (plain variables and array indices), `++`/`--` as
statements or `for` updates, `if/else`, `while`, `do/while`,
classic `for`, `for-of` over arrays and strings, `return`,
`break`, `continue`, blocks. Explicit semicolons are required;
automatic semicolon insertion is refused rather than guessed.
`continue` inside a `for` with an update clause is refused (the
update would be skipped); use `while` with an explicit increment.

Expressions: arithmetic (`+ - * / % **` with small literal
exponent), `===`/`!==` and relational comparisons, `&&`/`||`/`!`
on provably-boolean operands, template literals with `${...}`
interpolation, string concatenation with JS coercion made
explicit, array literals (homogeneous), indexing, `.length`,
ternary is refused (rewrite as if/else).

The number problem: JS has one `number` type, Ache has `int` and
`float`. Inference is evidence-based and fail-closed:

- Strong int evidence: `%`, array/string index position, integer
  literal at a call site in the same file.
- Float evidence: fractional/exponent literals, `/`, `Math.*`
  float functions.
- String evidence: string methods, comparison/concatenation with
  string literals, string literal at a call site.
- Weak evidence alone (`x * 2`, `x < 10`) does **not** prove
  `int` — a JS caller may pass `1.5` — so
  `function double(x) { return x * 2; }` is refused with
  `ambiguous-type`. Mixed int+float evidence widens to `float`;
  passing a float where an int was inferred is refused.

Builtins and methods: `console.log` (any arity, space-joined,
JS formatting), `console.error`, `parseInt` (radix supported),
`parseFloat`, `String`/`Number`/`Boolean` (restricted, see
refusals), `Number.isNaN/isFinite/isInteger`;
`Math.floor/ceil/trunc/round/sqrt/abs/min/max/sign/pow` (small
literal exponent), `Math.PI`, `Math.E`;
string `.length`, `.indexOf/.lastIndexOf`, `.includes`,
`.startsWith/.endsWith`, `.slice/.substring` (JS negative/clamp
semantics), `.charAt`, `.charCodeAt` (byte semantics),
`.toUpperCase/.toLowerCase`, `.trim`, `.split(sep)` (variable initializer only, empty-receiver fixup), `.replace`
(first occurrence), `.replaceAll`, `.repeat`, `.padStart/.padEnd`
(single-character pad), `.concat`;
array `.length`, `.push`, `.pop`, `.join` (string arrays),
`.sort()` (string arrays only), `.reverse`.

### JavaScript semantics traps (refused, not approximated)

| Trap | Behavior |
|---|---|
| `==` / `!=` loose equality | Refused (`loose-equality`); use `===` / `!==`. `===` between provably different types folds to `false` |
| Truthiness of computed values | Refused (`ambiguous-truthiness`); conditions must be boolean or a plain variable/literal of known type (`x !== 0`, `s.length > 0`). `&&`/`||` on non-booleans refused (JS returns an operand) |
| `+` string coercion | Converted with explicit conversion when the other type is provable; arithmetic on strings/booleans otherwise refused |
| Default `sort()` on numbers | Refused: JS sorts lexicographically (`[10, 9]` stays). Write the numeric loop. String arrays convert to `sort_strings` as a statement; `sort()`/`reverse()` used as a value are refused (sort first, then use the array) |
| Bitwise `<< >> & | ^ ~` | Refused: JS bitwise is 32-bit, Ache ints are 64-bit |
| Float `%` | Refused; integer remainder converts directly (same truncating semantics). Integer `% 0` traps where JS yields `NaN`; float division by zero prints `Infinity`/`NaN` as in JS |
| `null` / `undefined` / `?.` / `??` | Refused; Ache has no null |
| Objects, classes, `this`, `new` | Refused; no struct lowering for JS yet |
| Closures, arrow functions, callbacks (`.map/.filter/...`) | Refused; lift to top-level functions, write explicit loops |
| `async`/`await`, generators, `try/catch`, `switch`, labels | Refused with a named diagnostic |
| `var`, hoisting, destructuring, spread, default/rest params | Refused |
| Regex, `Date`, `JSON`, `Object.*`, `Array.*`, `eval` | Refused |
| `Math.random`, `Math.log/exp/sin/...` | Refused (nondeterministic / no Ache builtin) |
| Global `isNaN`/`isFinite` (coercing) | Refused; use `Number.isNaN` / `Number.isFinite` |
| Array returns, mutation of an array parameter, `.includes/.indexOf/.slice` on arrays | Refused; read-only `[int]`/`[string]` parameters inferred from call sites convert |
| Float/bool arrays | Refused; Ache arrays hold int or string elements today |
| String index out of bounds | Converts via `js_char_at`, returning `""` where JS yields `undefined` |
| Out-of-bounds array index / `pop()` on empty | Converts, but Ache **traps** where JS yields `undefined` — guard indices |
| Index assignment | `xs[xs.length] = v` appends, as in JS; a sparse index (`i > length`) **traps** where JS would create holes, and a negative literal index is refused (JS sets a property, not an element) |
| `parseInt`/`parseFloat` with no digits | Converts, but the helper **traps** (exit 1) where JS yields `NaN` |
| String indexing/length | Byte semantics; ASCII exact, non-ASCII differs from JS UTF-16 code units |
| Number formatting | `js_num_str` implements ECMAScript formatting (plain 1e-6 ≤ \|x\| < 1e21, exponent outside, `-0` → `0`) |
| String ordering `<` | Refused (UTF-16 code-unit order vs bytes) |
| Integer literals beyond 2^53-1 | Refused (`int-range`); already rounded in JS |

### What converts today (Go)

`language: "go"` (alias `"golang"`). Go is typed, so there is no
inference guessing: declared types drive emission. Differential
testing runs the original with `go run` (must be on `PATH`, or set
`ACHE_GO`; a missing toolchain returns a `runtime-unavailable`
diagnostic rather than a fake pass); conversion itself needs no Go
toolchain. A package without `func main` converts as a library and
gains an empty `fn main()` so the result checks as a program.

Functions and module structure:

- `package` clause (any name), imports of `fmt`, `strings`,
  `strconv`, `sort`, `math` only.
- Top-level functions with typed parameters and zero or one return
  value; grouped parameters (`a, b int`); recursion.
- Named struct types; value-receiver methods become
  `Type_Method(self, ...)` functions; `obj.Method()` and
  `obj.Field` rewrite accordingly.
- Package-level `var`/`const` (grouped or single) become globals.
- Locals colliding with Ache builtin names are renamed (`lower`
  becomes `lower_v`), never refused.

Types: `int`/`int64` → `int`, `float64` → `float`, `bool`,
`string`, `byte`/`rune` → `int` (code points / bytes), `[]int` and
`[]string` slices (read-only parameters convert; mutation
refused), `[]byte`/`[]rune` and `map[string]int` **inside
one function** (`[]byte` does not cross a function
boundary), struct types across boundaries. Untyped numeric constants adapt
(`ratio(7, 2)` for `float64` parameters). Zero values are emitted
explicitly (`var n int` → `let mut n = 0`, struct zero values field
by field).

Statements: `var`/`const` declarations, `:=` (including mixed
new/existing), assignment (including swaps `a, b = b, a`),
compound assignment, `++`/`--`, `if`/`else` (with init statement),
`for` (condition, three-clause with correct `continue` semantics,
range over slices with index and/or value, range over an integer),
`switch` (tag and tagless, multi-value cases, `default`),
`return`, `break`, `continue`.

Expressions: arithmetic including bitwise and `&^`, comparisons,
`&&`/`||`/`!`, indexing (slice, map, string byte), string slicing
`s[lo:hi]`, composite literals (`[]int{...}`, `map[string]int{...}`,
keyed and positional struct literals), conversions (`int(f)`
truncates, `float64(i)`, `string(rune)`), `len`, `append` in
assignment form, `make` for slices/maps, `min`/`max`.

Package subsets:

- `fmt.Println`/`Sprint`/`Sprintln` (Go spacing and formatting:
  `true`/`false`, shortest float with `2` not `2.0`, `+Inf`/`NaN`),
  `fmt.Printf`/`Sprintf` with `%d %s %v %t %q %f %g %%` (literal
  format; `Printf` must end with `\n`).
- `strings`: `ToUpper`, `ToLower`, `TrimSpace`, `Fields`, `Split`,
  `Join`, `Contains`, `HasPrefix`, `HasSuffix`, `Index`,
  `LastIndex`, `Count`, `Repeat`, `Replace`, `ReplaceAll`, and
  `strings.Builder` (`WriteString`/`String`/`Len`/`Reset` on a
  plain variable).
- `strconv.Itoa`, and `n, _ := strconv.Atoi(s)` (invalid input
  traps instead of returning an error).
- `sort.Ints`, `sort.Strings`; `math.Abs/Sqrt/Floor/Ceil/Max/Min`,
  `math.Pi`, `math.E`.

### Go semantics traps (preserved or refused, not approximated)

| Trap | Behavior |
|---|---|
| `-7 / 2 == -3`, `-7 % 2 == -1` (truncate toward zero) | Same in Ache (opposite of Python); `MinInt64 / -1` wraps in Go but traps in Ache, so int division goes through `go_div`; shifts ≥ 64 yield 0/sign-fill in Go but trap in Ache, so `<<`/`>>` go through `go_shl`/`go_shr` |
| `fmt.Println(2.0)` → `2`, `1234567.0` → `1.234567e+06` (Go exponent threshold is 1e6, not 1e16), `+Inf`, `NaN` | `go_ftoa` helper reformats shortest digits to Go `%g` thresholds |
| `fmt.Println(true)` → `true` | `go_bool_str` helper (Ache prints `1`) |
| Missing map key reads as zero | Guarded hoist: `if map_has(...)` before the statement; comma-ok `v, ok := m[k]` converts directly |
| Map iteration order is randomized | `range` over a map refused (`map-order`) except the collect-keys idiom, which becomes sorted `map_keys` (one order Go may produce) |
| `s[i]` is a byte, `len(s)` is bytes | Same in Ache (`byte_at`); ASCII exact, UTF-8 passes through as bytes |
| `range` over a string yields runes | Refused; use a byte index loop |
| String ordering `<` | `go_strcmp` byte-order helper (Ache has no string ordering) |
| `string(rune)` UTF-8-encodes | `go_rune_str` encoder (invalid code points become U+FFFD, as in Go); NUL in a string literal refused (`string-nul`) |
| `append` may reallocate / alias | Only `xs = append(xs, v)` (push) and copy-then-push forms convert; slice expressions refused except `xs = xs[:n]` truncation and string slicing |
| Multiple return values, `(T, error)` | Refused (`multiple-returns`); return a struct. Only comma-ok map reads and blank-error `Atoi` convert |
| Goroutines, channels, `select`, `defer`, `panic`/`recover` | Refused by name |
| Interfaces, generics, pointers, methods on pointers, closures, reflection | Refused by name |
| `int32`/`uint`/`float32`/complex widths | Refused (`unsupported-type`); Ache is int64/float64 |
| `[]float64`, `[]bool`, maps other than `map[string]int` | Refused; Ache arrays hold int or string |
| Slice returns, map parameters/returns, slice-parameter mutation | Refused (`container-boundary`); read-only `[]int`/`[]string` parameters convert |
| `fmt.Print` / `Printf` without trailing newline | Refused; Ache `print` always terminates the line |
| Printing a slice/map/struct with `fmt` | Refused; loop and print elements/fields |
| `delete(map, k)`, `cap`, `copy`, `clear` | Refused; no Ache equivalent yet |
| Nil map | A zero-value `var m map[string]int` declaration is refused (writing to a nil map panics in Go); initialize with `make` or a literal. A nil slice converts as an empty slice |
| Integer overflow | Wraps in both Go (int64) and Ache |

### What converts today (Rust)

`language: "rust"` (alias `"rs"`). Rust is typed, so there is no
inference guessing: declared types drive emission. Differential
testing compiles the original with
`rustc --edition=2021 -O -C overflow-checks=off` (must be on
`PATH`, or set `ACHE_RUSTC`; a missing toolchain returns a
`runtime-unavailable` diagnostic rather than a fake pass, and a
compile failure returns `rustc-compile-failed`); conversion itself
needs no Rust toolchain. A file without `fn main` converts as a
library and gains an empty `fn main()` so the result checks as a
program. Single file only: no Cargo, no crates.

Functions and module structure:

- `use std::collections::HashMap;` is the only import (plus
  `std::cmp::{min, max}`); everything else is
  `unsupported-import`.
- Top-level `fn` with typed parameters and zero or one return
  value; tail expressions; recursion; `pub` is stripped.
- Named/tuple/unit structs; inherent `impl` blocks: `&self` and
  owned-`self` methods become `Type_method(self, ...)` functions,
  associated functions `Type::new(...)` become `Type_new(...)`,
  `Self` resolves to the type.
- `&mut self` methods convert by return-and-writeback:
  `c.bump();` becomes `c = Counter_bump(c)`, and a value-returning
  `&mut self` method returns a generated wrapper struct so the
  call site writes back and reads the value. Chained
  `-> &mut Self` builder calls flatten into sequential
  writebacks; binding the `&mut Self` result as an alias is
  refused.
- Enums with unit or single-scalar-payload variants; `match` as
  expression or statement, literal/variant/wildcard patterns,
  or-patterns; guards are refused.
- Scalar `const` items become globals; associated consts become
  `Type_NAME` globals. Locals colliding with Ache builtin names
  are renamed (`lower` becomes `lower_v`), never refused.
- `#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]` and
  `#[allow(...)]` are accepted (each trait's *use* is converted
  or refused at the use site); other attributes are refused.

Types: `i64`/`isize` -> `int`, `f64` -> `float`, `bool`,
`String`/`&str` -> `string`, `Vec<i64>`/`Vec<String>`/`Vec<&str>`
and `HashMap<String, i64>` **inside one function**; read-only
`&[i64]`/`&[String]` parameters convert, structs and
enums across boundaries. `usize` is only for lengths and indexes
(`xs.len()`, `xs[i]`, `as` casts in index position); declaring a
`usize` parameter is refused. Other widths (`i32`, `u64`, `f32`,
`char`, `i128`) are refused (`unsupported-type`); Ache is
int64/float64.

Statements: `let`/`let mut` with optional annotation, shadowing,
assignment and compound assignment (including field/index
places), `if`/`else`, `while`, `loop` (including `break value`),
`for` over ranges (`a..b`, `a..=b`, `.rev()`, `.step_by(k)`),
`for &x in &vec`, `for b in s.bytes()`, `match`, `return`,
`break`, `continue`. `if`/`match`/block/`loop` also convert in
value position (`let x = if c { a } else { b };`) via
destination-passing temporaries.

Expressions: arithmetic including bitwise, comparisons,
`&&`/`||`/`!` (bool `&`/`|` keep eager evaluation), indexing
(Vec and HashMap), struct literals (keyed, shorthand,
`..base` update), `as` casts (`i64 as f64` exact,
`f64 as i64` saturating like Rust, `usize`/`i64` identity in
index domain), `vec![...]` / `vec![x; n]`, `String::new/from`,
`Vec::new`, `HashMap::new`, `i64::MAX/MIN`, `f64::INFINITY/NAN`.

Std subsets:

- `println!`/`eprintln!`/`format!` with `{}`, `{0}`, `{name}`,
  `{:?}` for scalars and strings, `{:.n}` fixed float (exact
  round-half-even on the binary value), `{:>n}`/`{:<n}`/`{:^n}`
  padding; `print!` only with a trailing newline. Debug
  formatting of containers/structs is refused.
- String methods: `len`, `is_empty`, `contains`, `starts_with`,
  `ends_with`, `trim`, `trim_start`, `trim_end`, `to_uppercase`,
  `to_lowercase`, `to_ascii_uppercase/lowercase`, `replace`,
  `replacen`, `repeat`, `push_str`, `push` (char literal),
  `clear`, `clone`/`to_string`/`to_owned`/`as_str`,
  `split_whitespace().collect()`, `split(c).collect()`,
  `split_whitespace().next().unwrap_or(d)`, byte slicing
  `&s[lo..hi]` with char-boundary checks.
- Vec methods: `push`, `pop().unwrap()/unwrap_or(d)`, `insert`,
  `remove`, `clear`, `truncate` (guarded: Rust no-ops past the
  end), `len`, `is_empty`, `contains`, `sort`, `sort_unstable`,
  `reverse`, `swap`, `clone` (deep copy), `join`,
  `get(i).copied().unwrap_or(d)`, `first()/last().unwrap_or(d)`.
- HashMap methods: `insert`, `get(k).copied().unwrap_or(d)`,
  `m[k]`, `contains_key`, `len`, `is_empty`, `remove` (rebuild),
  `clear`, `clone`, `keys().cloned().collect()` (sorted),
  `*m.entry(k).or_insert(v) += x`, and
  `if let Some(v) = m.get(k)`.
- Numbers: `abs`, `pow`, `min`, `max`, `wrapping_add/sub/mul/
  neg/div/rem`, `sqrt`, `floor`, `ceil`, `is_nan`, `is_infinite`,
  `is_finite`, `powi`, `to_string`.

### Rust semantics traps (preserved or refused, not approximated)

| Trap | Behavior |
|---|---|
| Integer overflow: debug panics, release wraps | **Release semantics are pinned**: plain arithmetic wraps exactly like Ache int64, and differential testing compiles with `-O -C overflow-checks=off`. Debug panic-on-overflow is not reproduced. `checked_*`/`saturating_*`/`overflowing_*` are refused rather than approximated |
| `-7 / 2 == -3`, `-7 % 2 == -1` (truncate toward zero) | Same in Ache; division/modulo by zero and `i64::MIN / -1`, `i64::MIN % -1` panic in every Rust profile, so int `/` and `%` go through `rs_div`/`rs_rem` helpers that exit 101 like a panic (Ache native `%` would return 0 for `MIN % -1`) |
| Shifts `1 << 64`: debug panics, release masks the count | Masked via `rs_shl`/`rs_shr` (`n & 63`), matching the pinned release profile |
| `f64 as i64` saturates (NaN -> 0, huge -> MAX) | `rs_f64_to_i64` exact saturating helper; `i64 as f64` is `(x * 1.0)`, same IEEE rounding |
| `usize` casts | Identity in the index/length domain only; `usize` arithmetic beyond that and narrow casts (`as u8`, `as i32`) are refused |
| `println!("{}", 2.0)` -> `2`, `1e20` prints in full, never an exponent; `{:?}` keeps `.0` | `rs_ftoa` (Display, always positional) and `rs_ftoa_debug` helpers; `{:.n}` is `rs_fixed`, exact round-half-even (2.5 -> `2`, 0.125 -> `0.12` at two places) |
| `println!("{}", true)` -> `true` | `rs_bool_str` helper (Ache prints `1`) |
| HashMap iteration order is randomized | Iteration refused (`map-order`) except `keys().cloned().collect()`, which becomes sorted `map_keys`; sort after collecting, as the samples do |
| `m[k]` missing key panics; `get` returns `Option` | `map_get` traps (exit 1 vs panic 101, stdout identical); `get().copied().unwrap_or(d)` and `if let Some(v)` convert with a `map_has` guard |
| `&s[lo..hi]` panics off char boundaries | `rs_slice` checks bounds and UTF-8 boundaries; string `len` is bytes in both |
| Ownership, borrowing, lifetimes | Erased only where value semantics are provable (`&str` params, `&self`, `&vec` iteration, `contains(&v)`); reference parameters, `&mut` params, stored references, and lifetimes are refused |
| Generics, traits, closures, iterators, async, unsafe, threads, macros beyond the supported set | Refused by name with per-line diagnostics |
| `Option`/`Result` types, `?`, general `unwrap` | Refused, except the sanctioned `get`/`pop`/`first`/`last` Option shapes above |
| Panic exit code 101 vs Ache trap exit 1 | Converter-generated panics (`panic!`, `assert!`, division helpers) exit 101; native traps (index, missing key) exit 1. Differential comparison is stdout + exit code, so panic-path programs report not identical |

### What converts today (C)

`language: "c"`. C is typed, so declared types drive emission.
Differential testing compiles the original with
`cc -std=c11 -O2 -fwrapv ... -lm` (`cc` on `PATH`, or set
`ACHE_CC`; a missing toolchain returns a `runtime-unavailable`
diagnostic rather than a fake pass, and a compile failure returns
`cc-compile-failed`); conversion itself needs no C toolchain. A
file without `main` converts as a library and gains an empty
`fn main()` so the result checks as a program. Single file only:
`#include` is limited to `stdio.h`, `stdlib.h`, `string.h`,
`math.h`, `stdbool.h`, `stdint.h`, `stddef.h`, `limits.h`,
`ctype.h`, `assert.h`, `inttypes.h`; quoted includes and other
headers are `unsupported-import`. Object-like `#define` macros
expand; function-like macros are refused (write a function).

Functions and module structure:

- Top-level functions with typed parameters and zero or one
  return value; prototypes, recursion, mutual recursion.
- `int main(void)` and `int main(int argc, char **argv)`
  (`argc` is `arg_count()`, `argv[i]` is `arg(i)`); the return
  value is the exit code.
- Structs (named or `typedef struct { ... } Name;`) pass and
  return by value; positional, designated, and partial
  initializers zero-fill. Nested structs convert; array fields
  do not.
- Enums become integer constants. Simple `typedef` aliases are
  erased. Globals (mutable, `const`, `static`) and `static`
  locals convert; global initializers must be constant.
- Names colliding with Ache builtins are renamed (`len` becomes
  `len_v`), never refused.

Types: the pinned profile is LP64. `char`/`short`/`int` and
their unsigned forms keep their C widths (the converter
normalizes after every operation, so `int` overflow wraps at 32
bits); `long`/`long long`/`size_t`/`int64_t` are Ache `int`;
`double` is Ache `float`; `bool`/`_Bool` is an int 0/1;
`char *`/`const char *` is an Ache string value; fixed arrays
`int a[N]` and `char *names[N]` live inside one function or as
globals; `char buf[N]` is a mutable string value. Refused
(`unsupported-type`): `float`, `long double`, unsigned 64-bit,
pointers other than `char *`, arrays of `double`/struct,
multi-dimensional arrays. Read-only integer/string array
parameters (`int xs[]`, `char *names[]`) convert; writes
through them are refused.

Statements: declarations with initializers, assignment and
compound assignment (including field/index places), `if`/`else`,
`while`, `do`/`while` (continue re-tests the condition), `for`
(continue runs the increment), `switch` with exact fallthrough
(including into and past `default`), `break`, `continue`,
`return`. `goto` is refused.

Expressions: arithmetic including bitwise and shifts,
comparisons, `&&`/`||`/`!` (short-circuit, int 0/1 result),
ternary, comma in statement/for positions, casts between
numeric types and `char *`, `sizeof` for scalar types, fixed
arrays, and string literals, indexing (arrays, `char *` bytes
with `s[len]` reading 0), struct field access, string walking
(`p++`, `*p`, `s + n`). Prefix/postfix `++`/`--` convert as
statements and in `for` clauses, not nested inside expressions.
Address-of, dereference of non-string pointers, pointer
arithmetic beyond string walking, and function pointers are
refused.

Std subsets:

- `printf`/`fprintf` (stdout/stderr)/`sprintf`/`snprintf` with
  a literal format: `%d %i %u %x %X %o %c %s %f %e %E %g %G %%`,
  flags `- + space 0 #`, width/precision including `*`, length
  modifiers `hh h l ll z t`. `puts`, `putchar`, `fputs`, `fputc`.
  Output without a trailing newline works.
- `string.h`: `strlen`, `strcmp`, `strncmp`, `strcpy`, `strcat`,
  `strncpy`, `strncat` (destination must be a local char buffer;
  capacity is not modeled), `strchr`, `strrchr`, `strstr`
  (suffix string, or `""` for NULL; `== NULL` tests convert
  exactly), `strdup`.
- `stdlib.h`: `atoi`, `atol`, `atoll`, `atof` (prefix parsing,
  like C), `abs`, `labs`, `llabs`, `exit`. `malloc`/`calloc`/
  `realloc`/`free` and `qsort` are refused.
- `math.h`: `sqrt`, `floor`, `ceil`, `fabs`, and `pow` with a
  small constant integer exponent or `0.5`. The rest of `math.h`
  is refused.
- `ctype.h`: `isdigit`, `isalpha`, `isspace`, `isalnum`,
  `isupper`, `islower`, `toupper`, `tolower`. `assert` converts
  to a trap with exit 1.

### C semantics traps (preserved or refused, not approximated)

| Trap | Behavior |
|---|---|
| Signed overflow is UB in C | **Wrap semantics are pinned**: widths normalize two's-complement (`int` at 32 bits, `long long` at 64), and differential testing compiles with `-fwrapv` to match. Code whose compiled meaning relied on the optimizer exploiting UB cannot be recovered |
| Integer promotions and usual arithmetic conversions | Implemented in the converter: narrow types promote to `int`, `-1 < 1u` is false, `-1L < 1u` is true, `(unsigned char)255 + 1` is 256 |
| `-7 / 2 == -3`, `-7 % 2 == -1` (truncate toward zero) | Same in Ache; division by zero and `INT_MIN / -1` trap with exit 1 via `c_div`/`c_div32` instead of SIGFPE. `INT_MIN % -1` is 0 |
| Shifts with negative or too-large counts are UB | `c_shl`/`c_shr` trap with exit 1; counts are never masked. Right shift of negative values is arithmetic |
| `printf("%f", 2.675)` prints `2.67`, `%.20f` of 0.1 prints the exact expansion | `c_fmt_float` expands the exact decimal value of the binary double and rounds half-even; shortest-repr digits are never rounded. `%g` selection happens after rounding |
| `char` is signed on this profile; `buf[i]` past the end | Plain `char` reads sign-extend; `s[len(s)]` reads 0 like the NUL terminator. For a named `char buf[N]` whose bytes past the NUL are provably the initializer's zero fill, reads within capacity also read 0; other past-the-NUL reads trap rather than guess at trailing bytes |
| `char buf[N]` capacity, `strcpy` overflow | Writes are capacity-checked (`c_checkcap`/`c_setbyte` trap instead of corrupting memory). Writing a nonzero byte past the terminating NUL is refused when provable at conversion time and traps otherwise, since an Ache string cannot hold the NUL before it; writing zero there is a no-op |
| NULL strings | There is no null string: `strchr`/`strstr` misses and `return NULL` become `""`, so empty and null conflate except in `== NULL` tests on search calls, which convert exactly |
| `float` (32-bit) precision | Refused rather than widened silently; use `double` |
| Evaluation order of arguments/operands is unspecified in C | The converter sequences left to right with temporaries; unsequenced conflicting side effects (`i = i++`) are not detected and get the left-to-right meaning |
| `printf` return value, `puts`/`putchar` returns | Byte counts, like glibc. `%c` with value 0 traps (Ache strings cannot hold NUL); `putchar(0)` writes the NUL byte |
| Locale | The "C" locale is assumed; `setlocale` is refused |

### What is refused, and why

Every refusal is `{line, code, message}`. Common codes:

| Code | Meaning | Agent's move |
|---|---|---|
| `unsupported-import` | `import` / `from` | Inline the dependency, or convert it as its own library first |
| `ambiguous-type` | Type cannot be proven | Add an annotation |
| `unsupported-type` | `list[...]` return, `dict[...]` parameter or return | Read-only `list[int]`/`list[str]` parameters convert; returns and dicts do not |
| `container-boundary` | `x in list`, container crossing a function boundary | Rewrite with an explicit loop, or keep the container inside one function |
| `empty-list` | `xs = []` with no element evidence | Annotate: `xs: list[int] = []` |
| `unsupported` | Generators, exceptions, decorators, `*args`, kwargs, comprehensions, lambda, async, `with`, tuple targets, slice steps, list slicing/repetition, `sum()` | Rewrite the construct in the supported subset |
| `unknown-call` | Call to a function not in the module | Convert or inline it first |
| `reserved-name` | Name collides with an Ache builtin/keyword | Rename |
| `int-range` | Literal outside int64 | Split the computation |
| `syntax` | Source does not parse | Fix the source |
| `unsupported-language` | Language not supported yet | `python`, `javascript`, `go`, `rust`, and `c` today |
| `multiple-returns` | Go function returns several values | Return a struct |
| `map-order` | Ranging over a Go map | Collect keys, sort, range over the slice |
| `container-boundary` | Slice/array return, map boundary, parameter mutation | Read-only array/slice parameters convert; mutation and returns do not |
| `loose-equality` | JS `==`/`!=` | Use `===`/`!==` |
| `const-reassign` | Assignment to a JS `const` | Use `let` |
| `unknown-name` | Undeclared variable | Declare it; implicit globals are not converted |

### Honest limits

- **Converted code inherits never-freed allocation.** Source
  programs relying on a GC (Python/JS/Go), `Drop` (Rust), or
  `free` (C) in a long loop grow memory without bound unless
  the Ache side marks and resets per iteration with
  `arena_mark()` / `arena_reset(m)` (and `arena_promote(s)`
  for a string that must survive). The arena names are
  reserved in every converter, so converted code cannot
  declare them; no source-language construct converts into an
  arena call automatically.

- **Read-only array parameters convert; returns and maps do
  not.** Python `list[int]`, JS inferred arrays, Go `[]int`,
  Rust `&[i64]`, and C `int xs[]` parameters become Ache
  `[int]`/`[string]` immutable views. Mutation through a
  parameter, array returns, and map boundaries are refused.
- **Python integers are checked int64.** Constant expressions
  that provably overflow int64 are refused (`int-range`); runtime
  `+ - * ** <<`, unary `-`, and `abs` trap on overflow instead of
  wrapping. Python arbitrary-precision results are never silently
  approximated.
- **Strings are bytes.** `len`, indexing and slicing are byte
  operations. ASCII converts exactly; non-ASCII text passes
  through as UTF-8 bytes but character semantics differ.
- **Float printing** goes through `str_float` (shortest
  round-trip, matching Python `repr`), never Ache's `%g`
  `print(float)`.
- **Dict values are int** (Ache maps are string → int). Dicts with
  other value types are refused at check time.
- **Bytes have no dedicated converter type.** Ache strings are
  byte strings and `to_bytes`/`from_bytes` bridge to `[int]`,
  but no converter emits them for a source bytes type: Python
  `bytes` literals, `bytes(...)`/`bytearray(...)` and
  `.encode()`,
  JavaScript `Uint8Array`/`Map`, Rust `Vec<u8>` and
  `.as_bytes()`, and C `unsigned char` buffers are refused.
  The sanctioned byte paths are Go `[]byte` inside one
  function, Rust `for b in s.bytes()`, and C `char` buffers
  (an Ache string value, signed reads).
- **No converter emits `Option`/`Result`.** Rust
  `Option`/`Result` types, `Ok`/`Err`/`Some` values and `?`,
  and Go `(T, error)` returns are refused, apart from the
  sanctioned shapes above (Rust `get`/`pop`/`first`/`last`
  with `unwrap_or`, Go comma-ok map reads and blank-error
  `strconv.Atoi`, Python `dict.get(k, default)`), which lower
  to `map_has`/`map_get_or` guards or traps — never to an
  Ache `Option`/`Result` value. Handle the missing/error
  case explicitly in the source before converting.
- Conversion speed is milliseconds for small libraries (the
  samples convert in ~1 ms); the expensive part is verification,
  which is also fast (check is tens of milliseconds).

## Tools

All tools return a JSON object as text content. `ok: false` with
diagnostics is data, not a protocol error; `isError` is set only
for unexpected failures and for failed check/build/run/format.

### convert_library

Convert a library/dependency to Ache.

Parameters:

- `language` (string, required): `"python"` (alias `"py"`), `"javascript"` (alias `"js"`), `"go"` (alias `"golang"`), `"rust"` (alias `"rs"`), or `"c"`.
- `code` (string, required): full source code.
- `name` (string, optional): library name, for reporting.

Returns: `{ok, ache_code, diagnostics, convert_ms, source_bytes,
ache_bytes, check}`. On success `check` is the `check_ache` result
for the converted code and is guaranteed `ok`. On refusal
`ache_code` is `null` and `diagnostics` lists `{line, code,
message}`.

### check_ache

Type-check Ache code with the stage0 compiler. Code strings
are self-contained: `use "path"` imports are refused, since
they would read a host file at compile time, outside the run
sandbox. Inline the library instead. The same refusal
applies to `build_ache`, `run_ache`, and
`estimate_footprint`.

Parameters: `code` (required).
Returns: `{ok, rc, stdout, stderr, ms}`. Exit codes: 0 ok, 1
source error, 2 usage/IO.

### build_ache

Compile Ache code to a native binary with `ache build` and
report sizes. The `backend` field is always `native`: the C
seed and `emit-c` are gone, so there is no C fallback. The
binary itself is not returned; use `run_ache` to execute.

Parameters: `code` (required).
Returns: `{ok, backend, binary_bytes, build_ms}` or
`{ok: false, stage, backend, rc, stdout, stderr}` where
`stage` is `build`.

### run_ache

Build and run Ache code sandboxed under bubblewrap: read-only
system directories, the temp working directory bound at /work,
no network and no host filesystem, plus timeout,
CPU/memory/file-size limits, a minimal environment, and output
capped at 1 MiB per stream (`output_truncated: true` when hit).
Without bubblewrap the run fails closed instead of executing
untrusted code on the host. Differential-test originals run
under the same isolation.

Parameters: `code` (required), `stdin` (optional string),
`timeout_ms` (optional, default 5000, max 60000).
Returns: `{rc, stdout, stderr, ms, binary_bytes, build_ms}`.
`rc` is `null` and `timed_out: true` on timeout. Runtime traps
exit 1 with the trap message on stderr; IO errors exit 2.

### format_ache

Reindent Ache code by brace depth, preserving line contents,
strings and comments. Refuses unbalanced braces.

Parameters: `code` (required).
Returns: `{ok, code}` or `{ok: false, code, error}`.

### explain_diagnostic

Explain an Ache diagnostic in plain language with the fix.

Parameters: `message` (required): the diagnostic text.
Returns: `{matched, explanation}`; `matched` is `null` when no
canned explanation applies.

### list_builtins

Every Ache builtin function name.
Returns: `{builtins: [...], count}`.

### language_reference

Query the language reference. Parameters: `topic` (optional):
one of `types`, `functions`, `control`, `strings`, `maps`,
`arrays`, `traps`, `conversion`. Without a topic, returns all.
Returns: `{topic, text}` or `{topics, text}`.

### differential_test

The verification step: convert a program, run the original and
the converted Ache, compare stdout and exit code byte for byte.
`identical: true` requires both sides to have actually launched
and finished with complete, valid UTF-8 stdout; launcher or
sandbox failure, timeout, signal death, truncation, and invalid
UTF-8 are `inconclusive`, never identical. A launched program
exiting nonzero compares normally.
The program needs a driver so both sides execute the same
workload: a `__main__` block (Python), top-level statements
(JavaScript, run under `node`), `func main` (Go, run under
`go run`; Rust, compiled with `rustc -O -C overflow-checks=off`),
or `int main` (C, compiled with `cc -std=c11 -O2 -fwrapv -lm`).

Parameters: `language`, `code` (both required).
Returns: `{ok, identical, original: {rc, stdout, stderr},
converted: {rc, stdout, stderr}, ache_code, convert_ms}`, or
`{ok: false, stage: "convert", diagnostics}`.

### estimate_footprint

Size and speed snapshot for Ache code.
Parameters: `code` (required).
Returns: `{source_bytes, check_ms, check_ok, binary_bytes,
backend, build_ms}`.

## Agent workflow recipes

### Convert a dependency

1. Read the dependency source. If it imports other modules,
   convert those first (bottom-up) or inline the used parts;
   `unsupported-import` diagnostics name the line.
2. `convert_library` with the full source.
3. On diagnostics: apply the named fix (annotate, inline,
   restructure containers to stay inside functions) and retry.
   Do not hand-edit converted code to silence a diagnostic without
   understanding it.
4. `differential_test` with a driver that exercises the library
   (the `__main__` block). Identical stdout + exit code is the
   bar. Add edge cases to the driver: negatives for `//`/`%`,
   empty containers, boundary values.
5. `estimate_footprint` on the converted code; compare
   `binary_bytes` against the original runtime footprint.
6. Integrate the converted file; keep the differential driver in
   the test suite so future changes re-verify.

### Write Ache from scratch

1. `language_reference` for the topics you need;
   `list_builtins` before inventing helpers.
2. Draft, then `check_ache`. On failure, `explain_diagnostic`
   with the stderr text.
3. `run_ache` with representative stdin; `format_ache` before
   committing.

### Verify a change

`check_ache` → `run_ache` (behavior) → `estimate_footprint`
(size/time regression). For converted code, always re-run
`differential_test` against the original source.

## Samples

`tools/ache-mcp/samples/` holds small libraries used by the test
suite. Python: `numtheory.py` (loops, lists, floor semantics),
`textstats.py` (dicts, f-strings, string methods), `shapes.py`
(class → struct + methods). JavaScript: `numtheory.js` (int/float
inference, `%`, `Math.*`), `textstats.js` (template literals,
string methods, `parseInt`/`parseFloat`), `arrays.js` (internal
arrays, string sort, explicit numeric sort loop). Go:
`numtheory.go` (typed functions, truncating division, float
printing), `textstats.go` (map zero-reads, `strings.*`,
`Sprintf`), `arrays.go` (slices, sorted map keys, struct methods).
Each converts in milliseconds and passes check; Python and
JavaScript differential-test identical (vs CPython and node), Go
samples run against pinned expected output and differential-test
identical when a Go toolchain is present. Rust: `fib.rs`
(recursion, truncating division), `vecstats.rs` (internal Vec),
`wordcount.rs` (HashMap, sorted keys), `counter.rs`
(struct + `&mut self` writeback), `shapes.rs` (enum + match),
`textproc.rs` (string methods, `format!`), `floatfmt.rs`
(Display vs `{:.n}`), `loops.rs` (if/loop/match expressions).
Rust samples run against pinned expected output and
differential-test identical when `rustc` is present. C:
`fib.c` (recursion, truncating division), `arrays.c` (fixed
arrays, `sizeof`), `textstats.c` (char buffers, `string.h`),
`shapes.c` (structs by value, switch fallthrough),
`floatfmt.c` (exact `printf` float formatting), `loops.c`
(do-while, globals, static locals), `numtheory.c` (integer
widths, unsigned wrap, enum, macros), `wordcount.c` (string
arrays, `strcmp`, `snprintf`). C samples run against pinned
expected output and differential-test identical against `cc`
unconditionally, since `cc` is a hard requirement.

## Testing

```sh
python3 tools/ache-mcp/test_mcp.py
```

Spawns the real server over stdio, runs the handshake, lists
tools, converts and differential-tests every sample, checks
refusal diagnostics, and exercises every tool. It is also wired
into `tests/run.sh`.
