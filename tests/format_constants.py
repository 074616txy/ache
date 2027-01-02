#!/usr/bin/env python3
"""Drift guard: FORMAT.md constants vs seed/ache.c constants.

The .acheb format numbers live twice: in the seed (enum, magic,
CRC/FNV parameters, caps) and in FORMAT.md (the specification
independent readers are written from). Extract both sides and
diff them, so changing one without the other fails the suite
instead of silently forking the format. No expected values are
hardcoded here; changing seed and doc together is a deliberate
format change and passes, changing either alone does not.

Usage: format_constants.py seed/ache.c FORMAT.md
Exit 0 = in sync, 1 = drift (diff printed), 2 = an anchor the
extraction relies on is gone (also a failure, never a pass).
"""
import difflib
import re
import sys


class AnchorError(Exception):
    pass


def one(pattern, text, label, flags=0):
    hits = re.findall(pattern, text, flags)
    if len(hits) != 1:
        raise AnchorError("%s: %d matches, want 1" % (label, len(hits)))
    return hits[0]


def num(text):
    return int(text.replace(",", ""), 0)


def seed_side(src):
    out = []
    # Node kinds: the enum is the only numeric definition; the
    # name table right after it must agree entry for entry.
    enum = one(r"enum \{ (N_PROGRAM[^}]*)\};", src, "kind enum")
    names = one(r"node_names\[\] = \{([^}]*)\};", src, "node_names")
    names = re.findall(r'"([a-z]+)"', names)
    value = 0
    kinds = []
    for entry in enum.split(","):
        entry = entry.strip()
        if not entry:
            continue
        m = re.fullmatch(r"(N_[A-Z]+)(?: = (\d+))?", entry)
        if not m:
            raise AnchorError("kind enum entry %r" % entry)
        if m.group(2) is not None:
            value = int(m.group(2))
        kinds.append((value, m.group(1)[2:].lower()))
        value += 1
    if [k[1] for k in kinds] != names:
        raise AnchorError("kind enum and node_names disagree")
    for value, name in kinds:
        out.append("kind.%d=%s" % (value, name))
    # Magic is written twice (pack and load); both copies count.
    magics = re.findall(r"magic\[8\] = \{([^}]*)\}", src)
    if len(magics) != 2:
        raise AnchorError("magic copies: %d, want 2" % len(magics))
    parsed = []
    for magic in magics:
        bs = []
        for tok in magic.split(","):
            tok = tok.strip()
            if tok.startswith("'"):
                bs.append(ord(tok[1]))
            else:
                bs.append(int(tok, 0))
        parsed.append(bs)
    if parsed[0] != parsed[1] or len(parsed[0]) != 8:
        raise AnchorError("magic copies disagree")
    out.append("magic=" + " ".join("%02X" % b for b in parsed[0]))
    # Version, flags, section order: writer and reader anchors
    # must agree with each other before either meets the doc.
    ver_w, flags_w = one(r"unsigned char ver = (\d+), flags = (\d+);",
                         src, "writer version/flags")
    ver_r = one(r"if \(version != (\d+)\)", src, "reader version")
    if ver_w != ver_r:
        raise AnchorError("writer/reader version disagree")
    one(r"if \(buf\[9\] != 0\)", src, "reader flags")
    out.append("version=%s" % ver_w)
    out.append("flags=%s" % flags_w)
    types_w = one(r"uint32_t types\[3\] = \{(\d+), (\d+), (\d+)\};",
                  src, "writer section order")
    types_r = one(r"nsec != 3 \|\| secs\[0\]\.type != (\d+) \|\| "
                  r"secs\[1\]\.type != (\d+) \|\| secs\[2\]\.type != (\d+)",
                  src, "reader section order")
    if types_w != types_r:
        raise AnchorError("writer/reader section order disagree")
    # Type number to name binding lives in the format comment.
    binding = one(r"Sections: 1 = AST, 2 = interned strings, 3 = meta\.",
                  src, "section type names")
    del binding
    name_of = {"1": "AST", "2": "strings", "3": "meta"}
    for t in ("1", "2", "3"):
        out.append("section.%s=%s" % (t, name_of[t]))
    out.append("order=" + ",".join(name_of[t] for t in types_w))
    # CRC and FNV parameters, scoped to their function bodies so
    # the seeded internal hashes cannot shadow them.
    crc = one(r"static uint32_t crc32_of.*?\n\}", src, "crc32_of", re.S)
    out.append("crc.poly=%s" % one(r"\((0x[0-9A-Fa-f]+)u &", crc, "crc poly"))
    if crc.count("0xFFFFFFFFu") != 2 or "crc >> 1" not in crc:
        raise AnchorError("crc init/xorout/reflection changed shape")
    out.append("crc.init=0xFFFFFFFF")
    out.append("crc.xorout=0xFFFFFFFF")
    fnv = one(r"static uint64_t fnv1a64.*?\n\}", src, "fnv1a64", re.S)
    basis = one(r"uint64_t h = (\d+)ULL;", fnv, "fnv basis")
    prime = one(r"h \*= (\d+)ULL;", fnv, "fnv prime")
    out.append("fnv.basis=%#x" % int(basis))
    out.append("fnv.prime=%#x" % int(prime))
    # Caps: evaluate the macro arithmetic with a whitelist.
    for macro, key in (("ACHE_MODULE_MAX_BYTES", "cap.bytes"),
                       ("ACHE_MODULE_MAX_AST_DEPTH", "cap.depth"),
                       ("ACHE_MODULE_MAX_STRINGS", "cap.strings"),
                       ("ACHE_MODULE_MAX_NODES", "cap.nodes")):
        expr = one(r"#define %s (.+)" % macro, src, macro)
        if src.count(macro) < 2:
            raise AnchorError("%s defined but never used" % macro)
        if not re.fullmatch(r"[0-9()*+ ]+", expr):
            raise AnchorError("%s expression %r" % (macro, expr))
        out.append("%s=%d" % (key, eval(expr)))  # digits and ops only
    return out


def doc_side(doc):
    out = []
    table = re.findall(r"^\| (\d+) \| ([a-z]+) \|", doc, re.M)
    if not table:
        raise AnchorError("kind table missing")
    for value, name in table:
        out.append("kind.%s=%s" % (value, name))
    magic = one(r"Magic \(8 bytes\): `([0-9A-F ]+)`", doc, "magic")
    out.append("magic=" + magic.strip())
    out.append("version=" + one(r"version u8 \(= (\d+)\)", doc, "version"))
    out.append("flags=" + one(r"flags u8 \(= (\d+)\)", doc, "flags"))
    bullets = re.findall(r"^- `(\d)` (AST|strings|meta):", doc, re.M)
    if len(bullets) != 3:
        raise AnchorError("section bullets: %d, want 3" % len(bullets))
    for t, name in sorted(bullets):
        out.append("section.%s=%s" % (t, name))
    order = one(r"exactly three\s+sections -- (\w+), (\w+), (\w+),",
                doc, "section order")
    out.append("order=" + ",".join(order))
    out.append("crc.poly=" + one(r"polynomial\s+(0x[0-9A-Fa-f]+)", doc,
                                 "crc poly"))
    out.append("crc.init=" + one(r"init (0x[0-9A-Fa-f]+)", doc, "crc init"))
    out.append("crc.xorout=" + one(r"final XOR (0x[0-9A-Fa-f]+)", doc,
                                   "crc xorout"))
    out.append("fnv.basis=%#x" % num(one(r"offset basis (0x[0-9a-f]+)",
                                         doc, "fnv basis")))
    out.append("fnv.prime=%#x" % num(one(r"prime\s+(0x[0-9a-f]+)",
                                         doc, "fnv prime")))
    out.append("cap.bytes=%d" % num(one(r"16 MiB \(([\d,]+) bytes\)", doc,
                                        "cap bytes")))
    out.append("cap.depth=" + one(r"depth is at most (\d+)", doc,
                                  "cap depth"))
    out.append("cap.strings=%d" % num(one(
        r"at most ([\d,]+)\s+interned strings", doc, "cap strings")))
    out.append("cap.nodes=%d" % num(one(
        r"at most ([\d,]+)\s+AST nodes", doc, "cap nodes")))
    return out


def main(argv):
    if len(argv) != 3:
        sys.stderr.write(__doc__)
        return 2
    try:
        seed = seed_side(open(argv[1]).read())
        doc = doc_side(open(argv[2]).read())
    except AnchorError as e:
        print("FAIL format constants: %s" % e)
        return 2
    if seed == doc:
        print("PASS format constants (%d values in sync)" % len(seed))
        return 0
    print("FAIL format constants drift: %s vs %s" % (argv[1], argv[2]))
    for line in difflib.unified_diff(seed, doc, argv[1], argv[2],
                                     lineterm=""):
        print(line)
    return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
