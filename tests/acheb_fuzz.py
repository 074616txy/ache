#!/usr/bin/env python3
"""Bounded deterministic mutation fuzz for the .acheb loader.

Usage: acheb_fuzz.py <ache-binary> <module.acheb> [more modules]

Mutations of packed modules -- truncations, byte flips, splices,
and checksum-repaired payload flips that reach the semantic
validators past the CRC gate -- must never crash, hang, or leak
partial output: `info` and `dump` agree, exit 0 or 1 only, and
exit 1 means empty stdout with a diagnostic on stderr. The seed
is fixed, so a failure reproduces exactly; the failing case is
kept at a printed temp path.
"""
import os
import random
import struct
import subprocess
import sys
import tempfile
import zlib

SEED = 20270101
TIMEOUT = 5


def varint(v):
    out = bytearray()
    while True:
        c = v & 0x7F
        v >>= 7
        if v:
            out.append(c | 0x80)
        else:
            out.append(c)
            return bytes(out)


def read_varint(data, at):
    v = shift = 0
    while True:
        c = data[at]
        at += 1
        v |= (c & 0x7F) << shift
        if not c & 0x80:
            return v, at
        shift += 7


def sections(data):
    """(type, table_crc_offset, payload_offset, length) per section."""
    count, at = read_varint(data, 10)
    table = []
    for _ in range(count):
        typ = data[at]
        at += 1
        length, at = read_varint(data, at)
        table.append([typ, at, None, length])
        at += 4
    for entry in table:
        entry[2] = at
        at += entry[3]
    return table


def repair_crc(data, entry):
    payload = bytes(data[entry[2]:entry[2] + entry[3]])
    crc = zlib.crc32(payload) & 0xFFFFFFFF
    data[entry[1]:entry[1] + 4] = struct.pack("<I", crc)


def module(strings, ast, nodes):
    sp = varint(len(strings)) + b"".join(
        varint(len(s)) + s for s in strings)
    mp = struct.pack("<Q", 0) + varint(nodes)
    secs = [(2, sp), (1, ast), (3, mp)]
    out = bytearray(b"\x89ACHE\r\n\x1a" + bytes([5, 0]) + varint(3))
    for typ, payload in secs:
        out += bytes([typ]) + varint(len(payload))
        out += struct.pack("<I", zlib.crc32(payload) & 0xFFFFFFFF)
    for typ, payload in secs:
        out += payload
    return bytes(out)


def node(kind, tid, kids):
    return bytes([kind]) + varint(0) + varint(1) + varint(1) \
        + varint(tid) + varint(kids)


def crafted():
    """(label, bytes, want_rc) modules pack cannot produce."""
    cases = []
    # One long float literal referenced 2000 times: validation is
    # per distinct string, so this loads in well under the
    # timeout instead of re-scanning per node.
    fl = b"1." + b"0" * 200000
    ast = node(0, 0, 1) + node(2, 1, 2) + node(3, 2, 1) \
        + node(18, 3, 0) + node(4, 0, 1) + node(10, 0, 1) \
        + node(24, 0, 2000) + node(20, 4, 0) * 2000
    cases.append(("float-ref-amplification",
                  module([b"main", b"->", b"int", fl], ast, 2007), 0))
    # Same shape with a long int literal of zeros.
    il = b"0" * 200000
    ast = node(0, 0, 1) + node(2, 1, 2) + node(3, 2, 1) \
        + node(18, 3, 0) + node(4, 0, 1) + node(10, 0, 1) \
        + node(24, 0, 2000) + node(19, 4, 0) * 2000
    cases.append(("int-ref-amplification",
                  module([b"main", b"->", b"int", il], ast, 2007), 0))
    # Same shape with one long qualified name: qualified names
    # validate once per string and class, not once per node
    # (each re-validation also copied the member name, which
    # retained about 200 MB here).
    qual = b"a." + b"b" * 100000
    ast = node(0, 0, 1) + node(2, 1, 2) + node(3, 2, 1) \
        + node(18, 3, 0) + node(4, 0, 1) + node(10, 0, 1) \
        + node(24, 0, 2000) + node(18, 4, 0) * 2000
    cases.append(("qual-ident-amp",
                  module([b"main", b"->", b"int", qual], ast, 2007), 0))
    # Caching must not cross strictness classes: a qualified
    # name accepted as trait or impl still rejects as tparam
    # or param, which take plain names only.
    ast = node(0, 0, 2) + node(34, 2, 0) + node(2, 1, 2) \
        + node(32, 2, 0) + node(4, 0, 0)
    cases.append(("qual-trait-then-tparam",
                  module([b"main", b"a.b"], ast, 5), 1))
    ast = node(0, 0, 2) + node(35, 2, 1) + node(18, 3, 0) \
        + node(2, 1, 2) + node(3, 2, 1) + node(18, 4, 0) \
        + node(4, 0, 0)
    cases.append(("qual-impl-then-param",
                  module([b"main", b"a.b", b"S", b"int"], ast, 7), 1))
    # A top-level use node carries no text; context validation
    # must not read through its null text pointer.
    ast = node(0, 0, 1) + node(1, 0, 1) + node(18, 1, 0)
    cases.append(("use-node", module([b"math"], ast, 3), 0))
    # The param "->" marker is not a name: the same string as an
    # ident is corrupt even after a param validated it.
    ast = node(0, 0, 1) + node(2, 1, 2) + node(3, 2, 1) \
        + node(18, 3, 0) + node(4, 0, 1) + node(10, 0, 1) \
        + node(18, 2, 0)
    cases.append(("arrow-ident",
                  module([b"main", b"->", b"int"], ast, 7), 1))
    # Context-validation amplification: one long interned name or
    # literal referenced by 1000 declarations/arms. Duplicate
    # checks key by interned identity, so peak RSS stays near the
    # module size; copying the text per reference retained about
    # 100 MB here. RSS is asserted in main for these labels.
    name = b"f" + b"f" * 99999
    strs = [b"S0", name, b"int"] + [b"S%d" % i for i in range(1, 1000)]
    ast = node(0, 0, 1000) + b"".join(
        node(25, 1 if i == 0 else i + 3, 1) + node(3, 2, 1)
        + node(18, 3, 0) for i in range(1000))
    cases.append(("struct-field-amp", module(strs, ast, 3001), 0))
    strs = [b"f0", name, b"f1", b"int"] + [b"f%d" % i for i in range(2, 1000)]
    ast = node(0, 0, 1000) + b"".join(
        node(2, 1 if i == 0 else i + 3, 2) + node(3, 2, 1)
        + node(18, 3, 0) + node(4, 0, 0) for i in range(1000))
    cases.append(("param-amp", module(strs, ast, 4001), 0))
    base = b"E" + b"e" * 99999
    strs = [b"main", b"x", b"A0", base] + [b"A%d" % i
                                           for i in range(1, 1000)]
    arms = b"".join(node(28, 0, 2)
                    + node(12, 3 if i == 0 else i + 4, 1)
                    + node(18, 4, 0) + node(18, 2, 0)
                    for i in range(1000))
    ast = node(0, 0, 1) + node(2, 1, 1) + node(4, 0, 1) \
        + node(10, 0, 1) + node(27, 0, 1001) + node(18, 2, 0) + arms
    cases.append(("variant-arm-amp", module(strs, ast, 4006), 0))
    lit = b'"' + b"a" * 99998 + b'"'
    one = node(27, 0, 3) + node(18, 2, 0) + node(28, 0, 2) \
        + node(21, 3, 0) + node(18, 2, 0) + node(28, 0, 2) \
        + node(18, 4, 0) + node(18, 2, 0)
    ast = node(0, 0, 1) + node(2, 1, 1) + node(4, 0, 1) \
        + node(10, 0, 1) + node(24, 0, 1000) + one * 1000
    cases.append(("match-lit-amp",
                  module([b"main", b"x", lit, b"_"], ast, 8005), 0))
    # Identity keying must not weaken duplicate detection: the
    # same long field twice in one struct, a repeated variant
    # arm, and two spellings of one string value all reject.
    ast = node(0, 0, 1) + node(25, 1, 2) + node(3, 2, 1) \
        + node(18, 3, 0) + node(3, 2, 1) + node(18, 3, 0)
    cases.append(("dup-long-field",
                  module([b"S", name, b"int"], ast, 6), 1))
    arm = node(28, 0, 2) + node(12, 3, 1) + node(18, 2, 0) \
        + node(18, 2, 0)
    ast = node(0, 0, 1) + node(2, 1, 1) + node(4, 0, 1) \
        + node(10, 0, 1) + node(27, 0, 3) + node(18, 2, 0) + arm * 2
    cases.append(("dup-variant-arm",
                  module([b"main", b"x", b"A"], ast, 14), 1))
    ast = node(0, 0, 1) + node(2, 1, 1) + node(4, 0, 1) \
        + node(10, 0, 1) + node(27, 0, 3) + node(18, 2, 0) \
        + node(28, 0, 2) + node(21, 3, 0) + node(18, 2, 0) \
        + node(28, 0, 2) + node(21, 4, 0) + node(18, 2, 0)
    cases.append(("dup-string-spelling",
                  module([b"main", b"x", b'"a\\tb"', b'"a\tb"'],
                         ast, 12), 1))
    # Node cap: past 1,000,000 nodes rejects whether the meta
    # count admits it or lies about it (the cap is enforced as
    # nodes are read, not from meta alone).
    ast = node(0, 0, 1) + node(2, 1, 1) + node(4, 0, 999998) \
        + node(9, 0, 0) * 999998
    cases.append(("node-cap-over",
                  module([b"main"], ast, 1000001), 1))
    cases.append(("node-cap-lying-meta",
                  module([b"main"], ast, 3), 1))
    return cases


def mutations(data, rng):
    yield "identity", bytes(data)
    for cut in range(0, len(data), 37):
        yield "truncate-%d" % cut, bytes(data[:cut])
    yield "append", bytes(data) + b"\x00\xff"
    secs = sections(data)
    for i in range(160):
        b = bytearray(data)
        mode = i % 4
        if mode == 0:  # raw flips: mostly die at the CRC gate
            for _ in range(rng.randint(1, 8)):
                b[rng.randrange(len(b))] = rng.randrange(256)
        elif mode == 1:  # repaired flips: reach semantic checks
            entry = secs[rng.randrange(len(secs))]
            for _ in range(rng.randint(1, 6)):
                at = entry[2] + rng.randrange(entry[3])
                b[at] ^= 1 << rng.randrange(8)
            repair_crc(b, entry)
        elif mode == 2:  # repaired whole-byte sets
            entry = secs[rng.randrange(len(secs))]
            for _ in range(rng.randint(1, 4)):
                at = entry[2] + rng.randrange(entry[3])
                b[at] = rng.choice([0, 1, 0x7F, 0x80, 0xFF])
            repair_crc(b, entry)
        else:  # splice: delete or duplicate a slice
            at = rng.randrange(len(b))
            span = rng.randint(1, 24)
            if rng.random() < 0.5:
                del b[at:at + span]
            else:
                b[at:at] = b[at:at + span]
        yield "mutate-%d" % i, bytes(b)


def write_case(data):
    # Unique per case: parallel suite runs must not overwrite
    # each other's module between the info and dump calls.
    fd, path = tempfile.mkstemp(prefix="ache-fuzz-", suffix=".acheb")
    with os.fdopen(fd, "wb") as f:
        f.write(data)
    return path


def run_case(exe, label, data, want=None, cmds=("info", "dump")):
    path = write_case(data)
    try:
        return run_case_at(exe, label, path, want, cmds)
    finally:
        os.unlink(path)


def run_case_at(exe, label, path, want=None, cmds=("info", "dump")):
    rcs = []
    for cmd in cmds:
        try:
            r = subprocess.run([exe, cmd, path],
                               capture_output=True, timeout=TIMEOUT)
        except subprocess.TimeoutExpired:
            return "%s %s: timeout" % (label, cmd)
        rcs.append(r.returncode)
        if r.returncode not in (0, 1):
            return "%s %s: rc=%d" % (label, cmd, r.returncode)
        if r.returncode == 1 and (r.stdout or not r.stderr):
            return "%s %s: rc=1 but stdout=%dB stderr=%dB" % (
                label, cmd, len(r.stdout), len(r.stderr))
        if cmd == "dump" and len(r.stdout) > 4194304:
            return "%s dump: stdout=%dB past the dump budget" % (
                label, len(r.stdout))
        if want is not None and r.returncode != want:
            return "%s %s: rc=%d, want %d" % (label, cmd,
                                               r.returncode, want)
    if len(rcs) == 2 and rcs[0] != rcs[1]:
        return "%s: info rc=%d, dump rc=%d" % (label, rcs[0], rcs[1])
    return None


def run_rss(exe, label, data, bound_kb=49152):
    """info must succeed without peak RSS past bound_kb (Linux)."""
    path = write_case(data)
    if not sys.platform.startswith("linux"):
        try:
            return run_case_at(exe, label, path, 0, ("info",))
        finally:
            os.unlink(path)
    pid = os.fork()
    if pid == 0:
        devnull = os.open("/dev/null", os.O_WRONLY)
        os.dup2(devnull, 1)
        os.dup2(devnull, 2)
        os.execv(os.path.abspath(exe), [exe, "info", path])
    _, status, ru = os.wait4(pid, 0)
    os.unlink(path)
    rc = os.waitstatus_to_exitcode(status)
    if rc != 0:
        return "%s info: rc=%d" % (label, rc)
    if ru.ru_maxrss > bound_kb:
        return "%s info: peak RSS %d KB over %d KB bound" % (
            label, ru.ru_maxrss, bound_kb)
    return None


def main(argv):
    if len(argv) < 3:
        sys.stderr.write(__doc__)
        return 2
    exe = argv[1]
    rng = random.Random(SEED)
    total = 0
    for path in argv[2:]:
        data = open(path, "rb").read()
        for label, blob in mutations(data, rng):
            total += 1
            err = run_case(exe, "%s:%s" % (path, label), blob)
            if err:
                kept = write_case(blob)
                print("FAIL acheb fuzz seed=%d %s "
                      "(case kept at %s)" % (SEED, err, kept))
                return 1
    for label, blob, want in crafted():
        total += 1
        # RSS amplification cases run info only; the long-literal
        # cases also dump, bounded by the dump budget assertion
        # in run_case.
        if label.endswith("-amp"):
            err = run_rss(exe, label, blob)
        else:
            err = run_case(exe, label, blob, want)
        if err:
            kept = write_case(blob)
            print("FAIL acheb fuzz seed=%d %s "
                  "(case kept at %s)" % (SEED, err, kept))
            return 1
    print("PASS acheb fuzz (%d cases, seed %d)" % (total, SEED))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
