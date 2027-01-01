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
  `float`, `bool` or `string`. Context that needs
  no types is checked too: `break`/`continue` only inside a
  loop, no reserved builtin name in a binding position (fn,
  struct, let, parameter, for variable, match binder) and no
  primitive type name on a struct or enum, no duplicate type,
  field, variant, function, global or parameter, no name
  colliding across those declaration kinds, and every match
  pattern is a wildcard, a literal
  (optionally negated), or a variant with at most one binder,
  with no duplicate arm. Readers reject anything else.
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

Limits: a module is at most 16 MiB (16,777,216 bytes) in total,
its AST depth is at most 512, and it holds at most 1,000,000
interned strings. Readers reject a file past the size limit
before parsing it and a module past either other limit as
corrupt, and `pack` refuses to write a module past any of the
three limits. The size limit is on the packed bytes, not the
source: dense source packs larger than itself, so a source
inside the source limit can still be refused by `pack` here.

## Tools

```sh
ache pack examples/fib.ache fib.acheb
ache info fib.acheb
ache dump fib.acheb
```
