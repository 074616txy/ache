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

Requirements: Python 3.9+, a C compiler (`cc`) for building the
seed compiler and compiled programs. The server builds the seed
compiler from `seed/ache.c` on first use and caches it; set
`ACHE_SEED=/path/to/ache` to use a prebuilt seed instead.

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
      "env": { "ACHE_SEED": "/path/to/ache/seed/ache" }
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
`check_ache`, or refuses with per-line diagnostics. It never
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

### What converts today (Python)

Functions and module structure:

- Top-level `def` with scalar parameters/returns
  (`int`, `float`, `str`, `bool`), annotated or inferable.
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
`.append`, `.pop()`, `.keys()`, `.split()` / `.split(sep)`,
`.join`, `.upper`, `.lower`, `.strip`, `.startswith`, `.endswith`,
`.replace`, `.find`, `.count`, `.sort()`.

Type inference: annotations win. Without them, the converter uses
defaults, literal comparisons, and arithmetic evidence; if a
parameter or return type is still ambiguous (the classic
`def double(x): return x * 2`), it refuses with
`ambiguous-type` and tells you to annotate. It never defaults a
parameter type, because that would silently narrow the caller's
contract.

### What is refused, and why

Every refusal is `{line, code, message}`. Common codes:

| Code | Meaning | Agent's move |
|---|---|---|
| `unsupported-import` | `import` / `from` | Inline the dependency, or convert it as its own library first |
| `ambiguous-type` | Type cannot be proven | Add an annotation |
| `unsupported-type` | `list[...]`/`dict[...]` parameter or return | Keep containers inside the function; pass scalars. Ache cannot pass arrays/maps across function boundaries yet |
| `container-boundary` | `dict.get(k, d)`, `x in list` | Rewrite with `map_has`/`map_get` or an explicit loop |
| `empty-list` | `xs = []` with no element evidence | Annotate: `xs: list[int] = []` |
| `unsupported` | Generators, exceptions, decorators, `*args`, kwargs, comprehensions, lambda, async, `with`, tuple targets, slice steps, list slicing/repetition, `sum()` | Rewrite the construct in the supported subset |
| `unknown-call` | Call to a function not in the module | Convert or inline it first |
| `reserved-name` | Name collides with an Ache builtin/keyword | Rename |
| `int-range` | Literal outside int64 | Split the computation |
| `syntax` | Source does not parse | Fix the source |
| `unsupported-language` | Language not supported yet | Only `python` today |

### Honest limits

- **Containers cannot cross function boundaries yet.** Ache arrays
  and maps are locals/globals only. Libraries whose API is
  `f(list) -> list` need restructuring (or a future Ache feature),
  and the converter says so instead of faking it.
- **Integers are int64 and wrap.** Python bigints do not convert;
  overflow behavior differs and is not checked.
- **Strings are bytes.** `len`, indexing and slicing are byte
  operations. ASCII converts exactly; non-ASCII text passes
  through as UTF-8 bytes but character semantics differ.
- **Float printing** uses Ache's `%g`-style formatting, not
  Python's `repr`. Differential tests will catch programs that
  print floats with many digits.
- **Dict values are int** (Ache maps are string → int). Dicts with
  other value types are refused at check time.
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

- `language` (string, required): `"python"` (alias `"py"`).
- `code` (string, required): full source code.
- `name` (string, optional): library name, for reporting.

Returns: `{ok, ache_code, diagnostics, convert_ms, source_bytes,
ache_bytes, check}`. On success `check` is the `check_ache` result
for the converted code and is guaranteed `ok`. On refusal
`ache_code` is `null` and `diagnostics` lists `{line, code,
message}`.

### check_ache

Type-check Ache code with the seed compiler.

Parameters: `code` (required).
Returns: `{ok, rc, stdout, stderr, ms}`. Exit codes: 0 ok, 1
source error, 2 usage/IO.

### build_ache

Compile Ache code to a native binary (via C emission + `cc` today)
and report sizes. The binary itself is not returned; use
`run_ache` to execute.

Parameters: `code` (required).
Returns: `{ok, binary_bytes, c_bytes, build_ms}` or
`{ok: false, stage, rc, stdout, stderr}` where `stage` is
`emit-c` or `cc`.

### run_ache

Build and run Ache code sandboxed: temp working directory,
timeout, CPU/memory/file-size limits, minimal environment.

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
The program needs a `__main__` driver (Python) so both sides
execute the same workload.

Parameters: `language`, `code` (both required).
Returns: `{ok, identical, original: {rc, stdout, stderr},
converted: {rc, stdout, stderr}, ache_code, convert_ms}`, or
`{ok: false, stage: "convert", diagnostics}`.

### estimate_footprint

Size and speed snapshot for Ache code.
Parameters: `code` (required).
Returns: `{source_bytes, check_ms, check_ok, binary_bytes,
c_bytes, build_ms}`.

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

`tools/ache-mcp/samples/` holds three small libraries used by the
test suite: `numtheory.py` (recursion-free loops, lists, floor
semantics), `textstats.py` (dicts, f-strings, string methods),
`shapes.py` (class → struct + methods). Each converts in ~1 ms,
passes check, and differential-tests identical.

## Testing

```sh
python3 tools/ache-mcp/test_mcp.py
```

Spawns the real server over stdio, runs the handshake, lists
tools, converts and differential-tests every sample, checks
refusal diagnostics, and exercises every tool. It is also wired
into `tests/run.sh`.
