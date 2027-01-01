# .acheb module format

Ache modules compile to `.acheb` files: deterministic, sectioned,
checksummed. Same source, same bytes, on any machine. A module is
recognized by its magic bytes, never by file name.

## Layout

Magic (8 bytes): `89 41 43 48 45 0D 0A 1A`

Then: version u8 (= 5), flags u8 (= 0), section_count varint.
Readers reject any other version and any nonzero flags byte:
the header is not CRC-covered, so those two bytes are the only
guard against reading a future format as this one.

Section table entry: type u8, length varint, crc32 u32.
Sections follow the table back to back, in table order.

Varints are unsigned LEB128 in canonical (shortest) form; readers reject overlong encodings. Fixed integers are little-endian.

Section types:

- `1` AST: preorder nodes. Each node is kind u8, flag varint, line varint, col varint, text_id varint
  (0 = none, else string index + 1), child_count varint, children.
  The root is a program node and no other node is; flag is 0 or
  1, and 1 only on a `let` (the mut bit); line and col are
  1-based and fit in a
  signed 32-bit int; text is present exactly on the kinds that
  carry a token (names, operators, literals) and absent on
  structural kinds; bool, nil, try, bin and un text is one of
  the fixed spellings the parser produces; child count and
  child kinds match the grammar for the node's kind (a bin has
  two expression children, a fn's parameters carry their types
  and it ends in a body block, a leaf has none, and so on); a try spelled `?.` only ever appears
  as the receiver child of a field node, a range `..` only
  ever as a for iterable (its bounds nest no range), an
  assignment target is an ident or a field/index chain rooted
  at one, a match has at least one arm, a wildcard match
  arm is last, an enum variant payload type is `int`,
  `float`, `bool` or `string`, and a `break` or `continue`
  only ever appears inside a `for` or `while` body. 
  A `let` has one child (its initializer) or two, the
  second being its type annotation -- an ident naming `int`,
  `float`, `bool` or `string`, an array node holding one
  at one; a generic `fn` or `struct` declaration leads with
  `tparam` children (one per type parameter, text naming it,
  no children of their own), and nowhere else does a `tparam`
  appear; a `typeapp` node spells a generic application
  `Box[int,...]` in type position or an explicit instantiation
  callee `id[int](...)` as a call's first child (its text is
  the generic name, its children are ident type arguments,
  at least one); a `let` has one child (its initializer) or
  two, the second being its type annotation -- an ident naming
  `int`, `float`, `bool` or `string`, an array node holding one
  ident naming one of those for `[int]` / `[string]` /
  `[float]` / `[bool]`, a call node spelling
  `Option[scalar]` / `Result[scalar,scalar]` /
  `map[string,int]` (callee ident `Option`, `Result` or `map`,
  arguments scalar idents), a `typeapp` node as above, or a
  `fntype` node spelling `fn(T,...) -> U` (parameter type
  nodes, then a `->` param carrying the return type; each
  `T`/`U` is a scalar ident, `void` for `U`, or a nested
  `fntype`); inside a generic declaration a type parameter
  ident stands where a scalar would in any of those shapes
  (`Box[T]`, `[T]`, `Option[T]`, `fn(T) -> T`, an annotation
  naming `T`); a `param`
  node (function or lambda parameter, return marker, struct
  field, enum variant) likewise carries at most one child,
  its type, in the same shapes, the ident there naming a
  scalar, struct or enum type. A `lambda` node holds its
  parameter params, an optional `->` return param, and a
  block or expression body.
  Declaration names (function, type, field, variant,
  parameter, let, for variable, match binder, type parameter)
  are never one of
  the reserved words `map`, `Option`, `Result`, `Ok`, `Err`,
  `Some`, `None`, `void`, `never` or `array`, and a type
  parameter or `typeapp` head is never a reserved type name
  or builtin name either; references may
  still spell them.
  Readers reject anything else. Line and col anchor the
  node at the token it was created for (a name, an operator, a
  keyword, the callee of a call, the first token of a match arm
  or expression statement; the program node anchors at 1:1), so
  a diagnostic about a node points at that token.
- `2` strings: count varint, then each length varint + bytes,
  in first-appearance order. Entries are non-empty, unique and
  NUL-free,
  every entry is referenced by the AST, and first references
  follow table order; readers reject an empty, duplicated, or
  unreferenced entry, an out-of-order first reference, and a
  count the section is too short to hold.
- `3` meta: source FNV-1a 64 hash (u64), node count varint.

A valid module has exactly three sections -- strings, AST,
meta, in that order -- each consumed exactly, with no trailing
bytes anywhere. Readers reject any other shape, and verify all
checksums before producing output.

No file paths are stored.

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
