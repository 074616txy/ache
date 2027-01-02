# .acheb module format

Ache modules compile to `.acheb` files: deterministic, sectioned,
checksummed. Packing the same source bytes with the same compiler
produces the same module bytes on any machine. A module is
recognized by its magic bytes, never by file name. No file paths,
timestamps, or compiler versions are stored.

This document is the complete specification of format version 5.
Readers reject anything that does not match it, including modules
with correct checksums whose tree is not one `pack` could have
written. The format is closed: there are no optional or unknown
sections and no extension mechanism. A reader for this version
rejects any other version number and any nonzero flags byte.

## Layout

Magic (8 bytes): `89 41 43 48 45 0D 0A 1A`

Then: version u8 (= 5), flags u8 (= 0), section_count varint (= 3).
Readers reject any other version and any nonzero flags byte:
the header is not CRC-covered, so those two bytes are the only
guard against reading a future format as this one.

Section table entry: type u8, length varint, crc32 u32.
Sections follow the table back to back, in table order, with no
alignment or padding. Lengths are payload lengths in bytes; the
table stores no offsets. A valid module has exactly three
sections -- strings, AST, meta, in that order -- each consumed
exactly, with no trailing bytes anywhere in the file or inside a
section.

Varints are unsigned LEB128 in canonical (shortest) form, at most
64 bits (10 bytes; the tenth byte carries only bit 0). Readers
reject overlong encodings and values past 2^64 - 1. Fixed
integers are little-endian.

Section CRCs are CRC-32/ISO-HDLC: reflected, polynomial
0xEDB88320, init 0xFFFFFFFF, final XOR 0xFFFFFFFF, computed over
the section payload only. The header and the section table are
not covered; readers check their shape directly. All checksums
are verified before any output is produced, and a corrupt module
leaves stdout empty for `info` exactly as for `dump`.

Section types:

- `1` AST: preorder nodes. Each node is kind u8, flag varint,
  line varint, col varint, text_id varint (0 = none, else
  string index + 1), child_count varint, children. The root
  is a program node and no other node is; flag is 0 or 1,
  and 1 only on a `let` (the mut bit); a bin node's
  in-memory operator id is not stored and is re-derived
  from its spelling on load; line and col are 1-based and
  fit in a signed 32-bit int; text is present exactly on
  the kinds that carry a token (names, operators, literals)
  and absent on structural kinds; bool, nil, try, bin and
  un text is one of the fixed spellings the parser
  produces; child count and child kinds match the grammar
  for the node's kind (a bin has two expression children,
  a fn's parameters carry their types and it ends in a
  body block except as a trait method signature, a leaf
  has none, and so on, per the table below); a `trait`
  node (text naming the trait) appears only as a program
  child and holds only `fn` signature children, whose
  children are parameter and return-marker params with no
  body block; an `impl` node (text naming the trait)
  likewise appears only as a program child and holds an
  ident child naming the target type, then `fn` method
  children ending in body blocks. A try spelled `?.` only
  ever appears as the receiver child of a field node, a
  range `..` only ever as a for iterable (its bounds nest
  no range), an assignment target is an ident or a
  field/index chain rooted at one, a match has at least
  one arm, a wildcard match arm is last, and a `break` or
  `continue` only ever appears inside a `for` or `while`
  body.
  Type nodes appear in exactly these positions: the
  optional second child of a `let` (its annotation), and
  the optional single child of a `param` node -- a
  function or lambda parameter, a `->` return marker, a
  struct field, an enum variant, or a trait or impl
  method parameter. A type node is one of: an ident; an
  array node holding exactly one ident, spelling `[T]`;
  a call node spelling `Option[T]` / `Result[T,U]` /
  `map[string,int]` (inside a generic declaration,
  `map[string,T]`; callee ident `Option`, `Result` or
  `map`, the remaining children scalar idents); a
  `typeapp` node spelling a generic application
  `Box[T,...]` (its text is the generic name, its
  children are scalar ident type arguments, at least
  one); or a `fntype` node spelling `fn(T,...) -> U`
  (parameter type nodes, then a `->` param carrying the
  return type; each `T`/`U` is a scalar ident, `void` for
  `U`, or a nested `fntype` -- no array type nests inside
  a `fntype`, a `typeapp`, or an `Option`/`Result`/`map`
  argument). Here a scalar is `int`, `float`, `bool` or
  `string`. In a `let` annotation an ident type names a
  scalar, and the element ident of an array type names a
  scalar too, so `[int]`, `[string]`, `[float]` and
  `[bool]` are all annotations pack writes. In a `param`
  an ident type names a scalar, struct or enum type (or
  `Self` in a trait method signature), and an array type
  likewise holds one scalar element ident: array types
  therefore appear as function parameter types, function
  return types, struct field types and enum variant
  payload types, always with a scalar element. Lambda
  parameters and lambda return markers are narrower:
  pack writes only a scalar ident or a `fntype` there,
  never an array type. The enum variant payload is
  narrower still: only a scalar ident or an array type
  over a scalar, never a struct/enum ident, `Option`,
  `Result`, `map`, `typeapp` or `fntype`. Inside a
  generic declaration a type parameter ident stands where
  a scalar would in any of those shapes (`Box[T]`, `[T]`,
  `Option[T]`, `fn(T) -> T`, an annotation naming `T`);
  a generic `fn` or `struct` declaration leads with
  `tparam` children (one per type parameter, text naming
  it, with ident children naming any trait bounds written
  after a colon), and nowhere else does a `tparam`
  appear. A `typeapp` node also spells an explicit
  instantiation callee `id[int](...)` as a call's first
  child. A `lambda` node holds its parameter params, an
  optional `->` return param, and a block or expression
  body.
  Declaration names (function, type, trait, field,
  variant, parameter, let, for variable, match binder,
  type parameter) are never one of the reserved words
  `map`, `Option`, `Result`, `Ok`, `Err`, `Some`, `None`,
  `void`, `never` or `array`, and a type parameter,
  `typeapp` head or trait name is never a reserved type
  name or builtin name either; references may still
  spell them. Trait and impl shapes are validated
  structurally only: whether the named trait and target
  exist, whether an impl provides exactly the trait's
  methods, and whether a bound is satisfied are checker
  questions, not reader questions. Context that needs no
  types is checked too: `break`/`continue` only inside a
  loop, no reserved builtin name in a binding position
  (fn, struct, let, parameter, for variable, match
  binder) and no primitive type name on a struct or enum,
  no duplicate type, field, variant, function, global or
  parameter, no name colliding across those declaration
  kinds, and every match pattern is a wildcard, a
  literal (optionally negated), or a variant with at most
  one binder, with no duplicate arm.
  Readers reject anything else. Line and col anchor the
  node at the token it was created for (a name, an
  operator, a keyword, the callee of a call, the first
  token of a match arm or expression statement; the
  program node anchors at 1:1), so a diagnostic about a
  node points at that token.
- `2` strings: count varint, then each length varint + bytes,
  in first-appearance order. Lengths are byte counts; entries
  are raw bytes with no encoding validation. Entries are
  non-empty, unique and NUL-free, every entry is referenced by
  the AST, and first references follow table order; readers
  reject an empty, duplicated, or unreferenced entry, an
  out-of-order first reference, and a count the section is too
  short to hold.
- `3` meta: source hash u64, node count varint. The hash is
  FNV-1a 64 (offset basis 0xcbf29ce484222325, prime
  0x100000001b3) over the exact source bytes, with no
  normalization. It is a provenance fingerprint: a reader has no
  source to check it against and accepts any value. The node
  count includes the root and must equal the number of AST
  nodes; readers reject a mismatch, and a count past the node
  limit below.

## AST section

Each node is kind u8, flag varint, line varint, col varint,
text_id varint (0 = none, else string index + 1), child_count
varint, then the children in order. The root is a program node
and no other node is. Flag is 0 or 1, and 1 only on a `let` (the
mut bit). Line and col are the 1-based start position of the
node's token and fit in a signed 32-bit int; no end position or
byte offset is stored.

Node kinds, with the text each carries and its children:

| value | kind | text | children |
|---|---|---|---|
| 0 | program | - | declarations (`use`, `fn`, `struct`, `enum`, `trait`, `impl`, `let`) |
| 1 | use | - | 1+ `ident` |
| 2 | fn | name | `tparam`*, `param`*, optional `param` `"->"`, `block` last |
| 3 | param | name or `"->"` | optional type node (see above) |
| 4 | block | - | statements (`let`, `if`, `for`, `while`, `return`, `expr`, `break`, `continue`) |
| 5 | let | name | expression, optional annotation type node |
| 6 | if | - | expression, `block`, optional `block` or `if` |
| 7 | for | loop variable | iterable expression, `block` |
| 8 | while | - | expression, `block` |
| 9 | return | - | optional expression |
| 10 | expr | - | 1 expression |
| 11 | call | - | callee expression, argument expressions |
| 12 | field | field name | 1 expression |
| 13 | index | - | base expression, index expression |
| 14 | bin | operator | 2 expressions |
| 15 | un | operator | 1 expression |
| 16 | try | `?` or `?.` | 1 expression |
| 17 | lambda | - | `param`*, optional `param` `"->"`, `block` or expression body last |
| 18 | ident | name | - |
| 19 | int | literal | - |
| 20 | float | literal | - |
| 21 | string | literal | - |
| 22 | bool | `true` or `false` | - |
| 23 | nil | `nil` | - |
| 24 | array | - | element expressions |
| 25 | struct | name | `tparam`*, `param`* fields, each with a type node |
| 26 | enum | name | `param`* variants, optional payload type (scalar `ident` or `[scalar]`) |
| 27 | match | - | scrutinee expression, `arm`* |
| 28 | arm | - | pattern, value expression |
| 29 | break | - | - |
| 30 | continue | - | - |
| 31 | fntype | - | parameter type nodes, `param` `"->"` carrying the return type |
| 32 | tparam | name | - |
  from its spelling on load; line and col are 1-based and
  fit in a signed 32-bit int; text is present exactly on
  the kinds that carry a token (names, operators, literals)
  and absent on structural kinds; bool, nil, try, bin and
  un text is one of the fixed spellings the parser
  produces; child count and child kinds match the grammar
  for the node's kind (a bin has two expression children,
  a fn's parameters carry their types and it ends in a
  body block except as a trait method signature, a leaf
  has none, and so on, per the table below); a `trait`
  node (text naming the trait) appears only as a program
  child and holds only `fn` signature children, whose
  children are parameter and return-marker params with no
  body block; an `impl` node (text naming the trait)
  likewise appears only as a program child and holds an
  ident child naming the target type, then `fn` method
  children ending in body blocks. A try spelled `?.` only
  ever appears as the receiver child of a field node, a
  range `..` only ever as a for iterable (its bounds nest
  no range), an assignment target is an ident or a
  field/index chain rooted at one, a match has at least
  one arm, a wildcard match arm is last, and a `break` or
  `continue` only ever appears inside a `for` or `while`
  body.
  Type nodes appear in exactly these positions: the
  optional second child of a `let` (its annotation), and
  the optional single child of a `param` node -- a
  function or lambda parameter, a `->` return marker, a
  struct field, an enum variant, or a trait or impl
  method parameter. A type node is one of: an ident; an
  array node holding exactly one ident, spelling `[T]`;
  a call node spelling `Option[T]` / `Result[T,U]` /
  `map[string,int]` (inside a generic declaration,
  `map[string,T]`; callee ident `Option`, `Result` or
  `map`, the remaining children scalar idents); a
  `typeapp` node spelling a generic application
  `Box[T,...]` (its text is the generic name, its
  children are scalar ident type arguments, at least
  one); or a `fntype` node spelling `fn(T,...) -> U`
  (parameter type nodes, then a `->` param carrying the
  return type; each `T`/`U` is a scalar ident, `void` for
  `U`, or a nested `fntype` -- no array type nests inside
  a `fntype`, a `typeapp`, or an `Option`/`Result`/`map`
  argument). Here a scalar is `int`, `float`, `bool` or
  `string`. In a `let` annotation an ident type names a
  scalar, and the element ident of an array type names a
  scalar too, so `[int]`, `[string]`, `[float]` and
  `[bool]` are all annotations pack writes. In a `param`
  an ident type names a scalar, struct or enum type (or
  `Self` in a trait method signature), and an array type
  likewise holds one scalar element ident: array types
  therefore appear as function parameter types, function
  return types, struct field types and enum variant
  payload types, always with a scalar element. Lambda
  parameters and lambda return markers are narrower:
  pack writes only a scalar ident or a `fntype` there,
  never an array type. The enum variant payload is
  narrower still: only a scalar ident or an array type
  over a scalar, never a struct/enum ident, `Option`,
  `Result`, `map`, `typeapp` or `fntype`. Inside a
  generic declaration a type parameter ident stands where
  a scalar would in any of those shapes (`Box[T]`, `[T]`,
  `Option[T]`, `fn(T) -> T`, an annotation naming `T`);
  a generic `fn` or `struct` declaration leads with
  `tparam` children (one per type parameter, text naming
  it, with ident children naming any trait bounds written
  after a colon), and nowhere else does a `tparam`
  appear. A `typeapp` node also spells an explicit
  instantiation callee `id[int](...)` as a call's first
  child. A `lambda` node holds its parameter params, an
  optional `->` return param, and a block or expression
  body.
  Declaration names (function, type, trait, field,
  variant, parameter, let, for variable, match binder,
  type parameter) are never one of the reserved words
  `map`, `Option`, `Result`, `Ok`, `Err`, `Some`, `None`,
  `void`, `never` or `array`, and a type parameter,
  `typeapp` head or trait name is never a reserved type
  name or builtin name either; references may still
  spell them. Trait and impl shapes are validated
  structurally only: whether the named trait and target
  exist, whether an impl provides exactly the trait's
  methods, and whether a bound is satisfied are checker
  questions, not reader questions. Context that needs no
  types is checked too: `break`/`continue` only inside a
  loop, no reserved builtin name in a binding position
  (fn, struct, let, parameter, for variable, match
  binder) and no primitive type name on a struct or enum,
  no duplicate type, field, variant, function, global or
  parameter, no name colliding across those declaration
  kinds, and every match pattern is a wildcard, a
  literal (optionally negated), or a variant with at most
  one binder, with no duplicate arm.

Text is present exactly on the kinds listed with text above and
absent on the rest. Fixed spellings: `bin` text is one of
`* / % + - << >> .. < > <= >= == != & ^ | && || = += -= *= /= %=`,
`un` text is one of `- ! ~`, `try` text is `?` or `?.`, `bool`
text is `true` or `false`, and `nil` text is `nil`. Name texts
(`fn`, `param`, `let`, `for`, `field`, `ident`, `struct`,
`enum`, `trait`, `impl`) are identifiers the lexer could produce:
`[A-Za-z_][A-Za-z0-9_]*` and not a keyword (`fn let mut if else
while for in return use struct enum match true false nil break
continue`); the one exception is the `param` text `"->"`.
Literal texts are the lexer's token spellings: an `int` is
decimal digits and underscores or `0x`/`0X` hex with at least
one hex digit, with magnitude at most 2^63 - 1, or 2^63 as the
direct child of a unary minus; a `float` adds a fraction and/or
an exponent and neither overflows to infinity nor underflows a
nonzero literal to zero; a `string` is the raw double-quoted
token, escapes only `\n \t \r \\ \"`, no unescaped quote and no
raw newline.

Placement rules: a `try` spelled `?.` only ever appears as the
receiver child of a `field` node, a range `..` only ever as a
`for` iterable (its bounds nest no range), an assignment target
(`=`, `+=`, `-=`, `*=`, `/=`, `%=`) is an `ident` or a
field/index chain rooted at one, and a wildcard match arm (a
bare `_` pattern) is last.

Context that needs no types is checked too: `break`/`continue`
only inside a loop (entering a `fn` or `lambda` resets loop
context), no reserved builtin name in a binding position (fn
name, struct name, let, fn parameter, for variable, match
binder other than `_`) and no primitive type name (`int`,
`float`, `bool`, `string`) on a struct or enum, no duplicate
type, field, variant, function, global or fn parameter, no name
colliding across those declaration kinds, and every match has
at least one arm whose pattern is a wildcard, a literal
(optionally negated int or float), or a variant `E.A` with at
most one binder, with no duplicate arm (duplicates are by
value: `0x10` duplicates `16`, and a variant pattern duplicates
regardless of binder). Undefined names and type mismatches are
not reader errors; `pack` runs the full checker before writing,
so a packed module passed it, but a hand-crafted module that
passes every rule here is not thereby type-correct.

## Limits

A module is at most 16 MiB (16,777,216 bytes) in total, its AST
depth is at most 512 (the root is depth 0, so the deepest node
sits 512 edges below it), it holds at most 1,000,000
interned strings, and it holds at most 1,000,000 AST nodes
(the root included). Readers reject a file past the size limit
before parsing it and a module past any other limit as
corrupt, and `pack` refuses to write a module past any of the
four limits. The node limit is enforced while the AST is read,
not from the meta count alone. The size limit is on the packed
bytes, not the source: dense source packs larger than itself,
so a source inside the source limit can still be refused by
`pack` here.

## Trust

Checksums here detect accidental corruption, not tampering:
CRC32 and FNV-1a are both forgeable by anyone who can rewrite
the file, and there is no signature or encryption. The string
table exposes names and literals in clear. Treat a module from
an untrusted source as untrusted input, however cleanly it
loads.
Source modules (`use "path.ache" as alias`, with `pub`
declarations visible as `alias.member`) are flattened before
packing: the stored program is the merged declaration list,
dependencies first, with imported declarations renamed
`alias.name` (pub) or `alias~name` (private; `alias#N` when an
alias was already taken by another module). Declaration and
reference name texts may therefore carry that qualified
spelling. A `use` node itself only appears in a hand-crafted
module: ident children for the legacy bare form, or a string
child (the path) with an optional ident child (the alias).

Limits: AST depth at most 512 and at most 1,000,000 interned
strings. Readers reject modules past either limit as corrupt, and
`pack` refuses to write one.

## Tools

```sh
ache pack examples/fib.ache fib.acheb
ache info fib.acheb
ache dump fib.acheb
```

`pack` lexes, parses, and checks the source first and writes
nothing if any step fails. `info` and `dump` validate the whole
module before printing. Corrupt modules exit 1 with a diagnostic
on stderr and empty stdout; usage and IO errors exit 2.

`dump` output is budgeted, as is `ache parse` on source: the
whole dump, indent and escaped text included, stays within
4,194,304 bytes by default. `ACHE_MAX_DUMP_BYTES` overrides
the budget (decimal bytes, at least 1024, clamped to
16,777,216; a malformed value is a usage error). A tree whose
dump fits prints in full; a larger one elides whole subtrees
that no longer fit, keeps its closing lines balanced, ends
with one `... (dump truncated: N of M nodes elided; ...)`
marker line, and still exits 0. Elision is tool behavior, not
module validity: an eliding module is valid, and `info` and
`pack` are unaffected.
