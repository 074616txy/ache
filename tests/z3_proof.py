"""Optional translation validation for native integer code generation.

Usage: python3 -I tests/z3_proof.py ./ache
Needs Python 3, a trusted native Ache CLI, and the Z3 shared library.
Without libz3 it prints a SKIP line and exits 0; set ACHE_Z3=1 to make
a missing library a failure instead. Fixtures are compiled in a
temporary directory; generated files are never executed.

Scope, stated narrowly: each obligation covers one decoded x86-64
instruction template in the generated ELF, assuming the documented
register inputs at that sequence. It does not prove reachability, the
ABI, the epilogue, or the rest of the compiler. A changed byte pattern
is unsupported and fails the check rather than skipping it.

Obligations: signed branch condition codes (with negated guards),
constant folding with 64-bit wrap, immediate and variable shifts
(arithmetic right shift, count guard), and the checked division and
modulo helpers (zero and INT64_MIN / -1 guards). Every obligation is
paired with a negative control that must stay satisfiable, so a
vacuous model cannot pass.
"""
import ctypes as C
import ctypes.util
import os
from pathlib import Path
import stat
import struct
import subprocess
import sys
import tempfile

MAX_ELF = 16 * 1024 * 1024


class ProofError(Exception):
    pass


class Z3:
    def __init__(self):
        name = ctypes.util.find_library("z3") or "libz3.so.4"
        try:
            lib = C.CDLL(name)
        except OSError:
            raise ProofError("libz3 not found")
        self.lib = lib
        p = C.c_void_p
        for fname, args, out in [
            ("Z3_mk_config", [], p), ("Z3_mk_context", [p], p),
            ("Z3_del_config", [p], None), ("Z3_del_context", [p], None),
            ("Z3_eval_smtlib2_string", [p, C.c_char_p], C.c_char_p),
        ]:
            f = getattr(lib, fname)
            f.argtypes, f.restype = args, out

    def check(self, smt):
        cfg = self.lib.Z3_mk_config()
        ctx = self.lib.Z3_mk_context(cfg)
        self.lib.Z3_del_config(cfg)
        try:
            out = self.lib.Z3_eval_smtlib2_string(ctx, smt.encode())
            if out is None:
                raise ProofError("z3 returned no result")
            return out.decode().strip()
        finally:
            self.lib.Z3_del_context(ctx)


HEADER = """
(set-option :timeout 10000)
(set-logic QF_BV)
(declare-const a (_ BitVec 64))
(declare-const b (_ BitVec 64))
"""


def bv(value):
    return "(_ bv%d 64)" % (value % (1 << 64))


class Obligations:
    def __init__(self, z3):
        self.z3 = z3
        self.proved = 0
        self.controls = 0

    def prove(self, label, smt, control_smt):
        verdict = self.z3.check(smt)
        control = self.z3.check(control_smt)
        print(label, verdict, "negative control", control)
        if verdict != "unsat" or control != "sat":
            raise ProofError("proof or negative control failed: " + label)
        self.proved += 1
        self.controls += 1


def compile_fixture(compiler, work, name, src):
    src_path = Path(work, name + ".ache")
    dest = Path(work, name + ".bin")
    src_path.write_text(src)
    env = {"PATH": "/none", "HOME": work, "TMPDIR": work, "LC_ALL": "C"}
    try:
        proc = subprocess.run(
            [compiler, "build", src_path.name, "-o", dest.name],
            cwd=work, env=env, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            timeout=30, start_new_session=True)
    except subprocess.TimeoutExpired:
        raise ProofError("compiler timed out on " + name)
    if proc.returncode != 0:
        raise ProofError("compiler failed on %s: %s" % (
            name, proc.stderr[:500].decode("utf-8", "replace")))
    if len(proc.stdout) > 65536 or len(proc.stderr) > 65536:
        raise ProofError("compiler output too large on " + name)
    st = os.lstat(dest)
    if not stat.S_ISREG(st.st_mode) or stat.S_ISLNK(st.st_mode):
        raise ProofError("compiler output is not a regular file: " + name)
    if st.st_size > MAX_ELF:
        raise ProofError("compiler output too large: " + name)
    fd = os.open(dest, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
    try:
        blob = os.read(fd, MAX_ELF + 1)
    finally:
        os.close(fd)
    if len(blob) > MAX_ELF:
        raise ProofError("compiler output too large: " + name)
    check_elf(blob)
    return blob


def check_elf(blob):
    if len(blob) < 64 or blob[:6] != b"\x7fELF\x02\x01" \
            or blob[18:20] != b"\x3e\x00":
        raise ProofError("expected x86-64 ELF")


def exec_spans(blob):
    ph = struct.unpack_from("<Q", blob, 32)[0]
    step, count = struct.unpack_from("<HH", blob, 54)
    if step < 56 or ph + count * step > len(blob):
        raise ProofError("program header table out of bounds")
    spans = []
    for i in range(count):
        kind, perms, off, _, _, size = struct.unpack_from(
            "<IIQQQQ", blob, ph + i * step)
        if kind == 1 and perms & 1:
            if off + size > len(blob):
                raise ProofError("executable segment out of bounds")
            spans.append((off, off + size))
    if not spans:
        raise ProofError("no executable segment")
    return spans


def find_unique(blob, pattern, label):
    hits = []
    start = 0
    while True:
        i = blob.find(pattern, start)
        if i < 0:
            break
        hits.append(i)
        start = i + 1
    if len(hits) != 1:
        raise ProofError("expected exactly one %s template, found %d"
                         % (label, len(hits)))
    return hits[0]


# --- branch condition codes -------------------------------------------------

SPEC = {"==": "=", "!=": "distinct", "<": "bvslt", ">=": "bvsge",
        "<=": "bvsle", ">": "bvsgt"}
JCC = {4: "zf", 5: "(not zf)", 12: "lt", 13: "(not lt)",
       14: "(or zf lt)", 15: "(not (or zf lt))"}
FLAGS = HEADER + """
(define-fun d () (_ BitVec 64) (bvsub a b))
(define-fun sign ((x (_ BitVec 64))) Bool (= ((_ extract 63 63) x) #b1))
(define-fun zf () Bool (= d (_ bv0 64)))
(define-fun oflag () Bool (and (xor (sign a) (sign b)) (xor (sign a) (sign d))))
(define-fun lt () Bool (xor (sign d) oflag))
"""


def branch_query(op, negated, cc):
    cond = "(%s a b)" % SPEC[op]
    if negated:
        cond = "(not %s)" % cond
    # Fallthrough loads 3 for a true source guard. Taken branch loads 8.
    return FLAGS + """
(assert (distinct (ite %s #x08 #x03) (ite %s #x03 #x08)))
(check-sat)
""" % (JCC[cc], cond)


def decode_branch(blob):
    # mov rbx,rdi / mov r12,rsi / cmp rbx,r12 / first byte of near Jcc
    prefix = bytes.fromhex("48 89 fb 49 89 f4 4c 39 e3 0f")
    pos = find_unique(blob, prefix, "comparison") + len(prefix)
    if pos + 5 > len(blob):
        raise ProofError("truncated branch")
    cc = blob[pos] - 0x80
    fall = pos + 5
    taken = fall + struct.unpack_from("<i", blob, pos + 1)[0]
    spans = exec_spans(blob)
    if not any(lo <= pos - len(prefix) < fall < taken <= hi - 7
               for lo, hi in spans):
        raise ProofError("branch exits the expected executable segment")
    for where, value in [(fall, 3), (taken, 8)]:
        if blob[where:where + 7] != bytes.fromhex("48 c7 c0") \
                + struct.pack("<i", value):
            raise ProofError("changed immediate result or branch target")
    if cc not in JCC:
        raise ProofError("unexpected condition code")
    return cc


def prove_branches(obl, compiler, work):
    for i, op in enumerate(SPEC):
        for negated in (False, True):
            guard = "a %s b" % op
            if negated:
                guard = "!(%s)" % guard
            src = ("fn cmp(a: int, b: int) -> int {\n"
                   "    while %s { return 3 }\n"
                   "    return 8\n"
                   "}\n"
                   "fn main() { print(cmp(4, 5)) }\n" % guard)
            blob = compile_fixture(compiler, work,
                                   "branch%d_%d" % (i, negated), src)
            cc = decode_branch(blob)
            # Redundant oracle: plain guard cc, negated is its complement.
            expect = {"==": 5, "!=": 4, "<": 13, ">=": 12,
                      "<=": 15, ">": 14}[op]
            if negated:
                expect ^= 1
            if cc != expect:
                raise ProofError("branch %s cc=%s, expected %s"
                                 % (guard, hex(cc), hex(expect)))
            obl.prove("branch %s cc=%s" % (guard, hex(cc)),
                      branch_query(op, negated, cc),
                      branch_query(op, negated, cc ^ 1))


# --- constant folding ---------------------------------------------------------

CONST_CASES = [
    ("9223372036854775807 + 1", "(bvadd %s %s)" % (bv(9223372036854775807), bv(1))),
    ("0 - 9223372036854775807 - 2",
     "(bvsub (bvsub %s %s) %s)" % (bv(0), bv(9223372036854775807), bv(2))),
    ("4611686018427387904 * 4", "(bvmul %s %s)" % (bv(4611686018427387904), bv(4))),
    ("(0 - 7) / 2", "(bvsdiv %s %s)" % (bv(-7), bv(2))),
    ("(0 - 7) % 2", "(bvsrem %s %s)" % (bv(-7), bv(2))),
    ("1 << 63", "(bvshl %s %s)" % (bv(1), bv(63))),
    ("(0 - 64) >> 3", "(bvashr %s %s)" % (bv(-64), bv(3))),
]


def decode_const(blob):
    # Frameless folded constant: movabs rax,imm64 or mov rax,imm32
    # (sign-extended), then leave / ret.
    hits = []
    for prefix, fmt, width in [(bytes.fromhex("48 b8"), "<q", 10),
                               (bytes.fromhex("48 c7 c0"), "<i", 7)]:
        start = 0
        while True:
            i = blob.find(prefix, start)
            if i < 0:
                break
            if blob[i + width:i + width + 2] == bytes.fromhex("5d c3"):
                hits.append(struct.unpack_from(fmt, blob, i + len(prefix))[0])
            start = i + 1
    if len(hits) != 1:
        raise ProofError("expected one folded-constant template, found %d"
                         % len(hits))
    return hits[0]


def prove_const_fold(obl, compiler, work):
    for i, (expr, model) in enumerate(CONST_CASES):
        src = ("fn f() -> int { return %s }\n"
               "fn main() { print(f()) }\n" % expr)
        blob = compile_fixture(compiler, work, "const%d" % i, src)
        value = decode_const(blob)
        smt = HEADER + "(assert (distinct %s %s))\n(check-sat)\n" \
            % (model, bv(value))
        control = HEADER + "(assert (distinct %s %s))\n(check-sat)\n" \
            % (model, bv(value + 1))
        obl.prove("const fold %s = %d" % (expr, value), smt, control)


# --- shifts -------------------------------------------------------------------

def prove_shifts(obl, compiler, work):
    # Immediate counts: mov rax,[rbp-8] / shl|sar rax,imm8 / leave / ret.
    for i, (op, opcode, model) in enumerate([
            ("<<", 0xe0, "bvshl"), (">>", 0xf8, "bvashr")]):
        for count in (1, 3, 63):  # count 0 folds to identity, no template
            src = ("fn f(a: int) -> int { return a %s %d }\n"
                   "fn main() { print(f(5)) }\n" % (op, count))
            blob = compile_fixture(
                compiler, work, "shiftimm%d_%d" % (i, count), src)
            pattern = bytes.fromhex("48 8b 45 f8 48 c1") + bytes([opcode])
            hits = []
            start = 0
            while True:
                i = blob.find(pattern, start)
                if i < 0:
                    break
                # The inlined copy in main has no leave/ret after it.
                if blob[i + len(pattern) + 1:i + len(pattern) + 3] \
                        == bytes.fromhex("c9 c3"):
                    hits.append(i)
                start = i + 1
            if len(hits) != 1:
                raise ProofError("expected one immediate shift template, "
                                 "found %d" % len(hits))
            pos = hits[0]
            imm = blob[pos + len(pattern)]
            smt = HEADER + ("(assert (distinct (%s a %s) (%s a %s)))\n"
                            "(check-sat)\n"
                            % (model, bv(count), model, bv(imm)))
            wrong = "bvlshr" if model == "bvashr" else model
            wrong_count = imm if model == "bvashr" else imm + 1
            control = HEADER + ("(assert (distinct (%s a %s) (%s a %s)))\n"
                                "(check-sat)\n"
                                % (model, bv(count), wrong, bv(wrong_count)))
            obl.prove("shift a %s %d imm=%d" % (op, count, imm),
                      smt, control)
    # Variable counts: cmp rsi,63 / ja trap / mov rcx,rsi / mov rax,rdi /
    # shl|sar rax,cl. The unsigned guard rejects negative counts too, so
    # the x86 count mask (count & 63) is the count itself.
    for i, (op, opcode, model) in enumerate([
            ("<<", 0xe0, "bvshl"), (">>", 0xf8, "bvashr")]):
        src = ("fn f(a: int, b: int) -> int { return a %s b }\n"
               "fn main() { print(f(100, 7)) }\n" % op)
        blob = compile_fixture(compiler, work, "shiftvar%d" % i, src)
        pattern = bytes.fromhex(
            "48 83 fe 3f 0f 87")  # cmp rsi,63; ja rel32
        expect = bytes.fromhex("48 89 f1 48 89 f8 48 d3") + bytes([opcode])
        hits = []
        start = 0
        while True:
            i = blob.find(pattern, start)
            if i < 0:
                break
            tail_at = i + len(pattern) + 4
            # The inlined copy in main has no leave/ret after it.
            if blob[tail_at:tail_at + 9] == expect \
                    and blob[tail_at + 9:tail_at + 11] \
                    == bytes.fromhex("c9 c3"):
                hits.append(i)
            start = i + 1
        if len(hits) != 1:
            raise ProofError("expected one variable shift template, "
                             "found %d" % len(hits))
        guard = "(bvule b %s)" % bv(63)
        masked = "(bvand b %s)" % bv(63)
        smt = HEADER + ("(assert %s)\n"
                        "(assert (distinct (%s a b) (%s a %s)))\n"
                        "(check-sat)\n" % (guard, model, model, masked))
        wrong = "bvlshr" if model == "bvashr" else model
        control = HEADER + ("(assert %s)\n"
                            "(assert (distinct (%s a b) (%s a %s)))\n"
                            "(check-sat)\n"
                            % (guard, model, wrong,
                               "(bvadd %s %s)" % (masked, bv(1))
                               if model == "bvshl" else masked))
        obl.prove("variable shift a %s b" % op, smt, control)


# --- checked division and modulo ----------------------------------------------

def decode_div_helper(blob, modulo):
    # Call site loads both operands then calls the checked helper.
    site = bytes.fromhex("48 8b 7d f8 48 8b 75 f0 e8")
    hits = []
    start = 0
    while True:
        i = blob.find(site, start)
        if i < 0:
            break
        # The inlined copy in main has no leave/ret after the call.
        if blob[i + len(site) + 4:i + len(site) + 6] \
                == bytes.fromhex("c9 c3"):
            hits.append(i)
        start = i + 1
    if len(hits) != 1:
        raise ProofError("expected one division call site, found %d"
                         % len(hits))
    pos = hits[0] + len(site)
    rel = struct.unpack_from("<i", blob, pos)[0]
    helper = pos + 4 + rel
    spans = exec_spans(blob)
    if not any(lo <= helper < hi for lo, hi in spans):
        raise ProofError("division helper outside executable segment")
    code = blob[helper:helper + 64]
    # test rsi,rsi / je trap / cmp rsi,-1 / jne ok / movabs rcx,INT64_MIN /
    # cmp rdi,rcx / je|jne ... ; trap targets are wildcards.
    head = bytes.fromhex("48 85 f6 0f 84")
    if code[:len(head)] != head:
        raise ProofError("changed division zero guard")
    rest = code[len(head) + 4:]
    cmp_neg = bytes.fromhex("48 83 fe ff 0f 85")
    if rest[:len(cmp_neg)] != cmp_neg:
        raise ProofError("changed division -1 guard")
    rest = rest[len(cmp_neg) + 4:]
    movabs = bytes.fromhex("48 b9") + struct.pack("<q", -(1 << 63))
    if rest[:len(movabs)] != movabs:
        raise ProofError("changed division INT64_MIN guard")
    rest = rest[len(movabs):]
    cmp_min = bytes.fromhex("48 39 cf 0f")
    if rest[:len(cmp_min)] != cmp_min:
        raise ProofError("changed division INT64_MIN compare")
    cc = rest[len(cmp_min)]
    rest = rest[len(cmp_min) + 1 + 4:]
    if modulo:
        # INT64_MIN % -1 returns 0; otherwise idiv and take rdx.
        if cc != 0x85 or rest[:3] != bytes.fromhex("48 31 c0") \
                or rest[3] != 0xc3:
            raise ProofError("changed modulo overflow case")
        rest = rest[4:]
        tail = bytes.fromhex("48 89 f8 48 99 48 f7 fe 48 89 d0 c3")
    else:
        if cc != 0x84:
            raise ProofError("changed division overflow guard")
        tail = bytes.fromhex("48 89 f8 48 99 48 f7 fe c3")
    if rest[:len(tail)] != tail:
        raise ProofError("changed idiv sequence")


def prove_div_mod(obl, compiler, work):
    int_min = bv(-(1 << 63))
    for i, (op, modulo, model) in enumerate([
            ("/", False, "bvsdiv"), ("%", True, "bvsrem")]):
        src = ("fn f(a: int, b: int) -> int { return a %s b }\n"
               "fn main() { print(f(100, 7)) }\n" % op)
        blob = compile_fixture(compiler, work, "divmod%d" % i, src)
        decode_div_helper(blob, modulo)
        # The decoded guards exclude exactly the cases where idiv traps:
        # b == 0, and a == INT64_MIN with b == -1 (modulo returns 0
        # there instead). Under the guards the helper result is the
        # signed BV operation; dropping the guards must be satisfiable.
        if modulo:
            result = ("(ite (and (= a %s) (= b %s)) %s (%s a b))"
                      % (int_min, bv(-1), bv(0), model))
            guard = "(distinct b %s)" % bv(0)
        else:
            result = "(%s a b)" % model
            guard = ("(and (distinct b %s) "
                     "(not (and (= a %s) (= b %s))))"
                     % (bv(0), int_min, bv(-1)))
        smt = HEADER + ("(assert %s)\n"
                        "(assert (distinct %s (%s a b)))\n"
                        "(check-sat)\n" % (guard, result, model))
        # Negative control: an off-by-one result must be refutable.
        # (Unsigned division as control bit-blasts a second divider
        # and times out on some libz3 versions.)
        control = HEADER + ("(assert %s)\n"
                            "(assert (distinct %s (bvadd (%s a b) %s)))\n"
                            "(check-sat)\n"
                            % (guard, result, model, bv(1)))
        obl.prove("checked a %s b" % op, smt, control)
        # Guard completeness: the excluded cases are exactly the
        # idiv-undefined ones.
        undefined = ("(or (= b %s) (and (= a %s) (= b %s)))"
                     % (bv(0), int_min, bv(-1)))
        if modulo:
            excluded = "(= b %s)" % bv(0)
            special = "(and (= a %s) (= b %s))" % (int_min, bv(-1))
            smt2 = HEADER + ("(assert (distinct %s "
                             "(and %s (not %s))))\n(check-sat)\n"
                             % (excluded, undefined, special))
            # Control: claiming b == 0 alone is undefined is false.
            control2 = HEADER + ("(assert (distinct %s %s))\n(check-sat)\n"
                                 % (excluded, undefined))
        else:
            smt2 = HEADER + ("(assert (distinct (not %s) %s))\n"
                             "(check-sat)\n" % (guard, undefined))
            control2 = HEADER + ("(assert (distinct (not %s) (= b %s)))\n"
                                 "(check-sat)\n" % (guard, bv(0)))
        obl.prove("a %s b guard completeness" % op, smt2, control2)


def main(argv):
    if len(argv) != 2:
        sys.stderr.write(__doc__)
        return 2
    compiler = str(Path(argv[1]).resolve(strict=True))
    if not os.access(compiler, os.X_OK):
        raise ProofError("compiler is not executable: " + compiler)
    try:
        z3 = Z3()
    except ProofError:
        if os.environ.get("ACHE_Z3") == "1":
            raise
        print("SKIP z3 proof: libz3 not found (set ACHE_Z3=1 to require it)")
        return 0
    obl = Obligations(z3)
    with tempfile.TemporaryDirectory() as work:
        prove_branches(obl, compiler, work)
        prove_const_fold(obl, compiler, work)
        prove_shifts(obl, compiler, work)
        prove_div_mod(obl, compiler, work)
    print("PASS z3 proof: %d obligations, %d negative controls"
          % (obl.proved, obl.controls))
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv))
    except ProofError as exc:
        sys.stderr.write("FAIL z3 proof: %s\n" % exc)
        sys.exit(1)
