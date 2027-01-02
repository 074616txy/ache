"""Thin Z3 oracle for tests/z3_proof.ache; no proof logic here.

Reads SMT-LIB queries from stdin, separated by a line containing
exactly ";;ache-query;;", and prints one verdict line per query
(the first line of Z3's reply, e.g. "unsat" or "sat"). Empty
input just probes that libz3 loads and prints nothing.

Exit codes: 0 ok, 3 libz3 not found, 1 oracle error. A malformed
query may make libz3 print its own error and exit nonzero; the
driver treats any exit other than 0 or 3 as a failure and never
trusts partial verdicts. The Ache driver owns fixtures, decoding,
obligations, and reporting.
"""
import ctypes as C
import ctypes.util
import sys

SEPARATOR = ";;ache-query;;"
MAX_INPUT = 16 * 1024 * 1024


def load_z3():
    name = ctypes.util.find_library("z3") or "libz3.so.4"
    try:
        lib = C.CDLL(name)
    except OSError:
        return None
    p = C.c_void_p
    for fname, args, out in [
        ("Z3_mk_config", [], p), ("Z3_mk_context", [p], p),
        ("Z3_del_config", [p], None), ("Z3_del_context", [p], None),
        ("Z3_eval_smtlib2_string", [p, C.c_char_p], C.c_char_p),
    ]:
        f = getattr(lib, fname)
        f.argtypes, f.restype = args, out
    return lib


def check(lib, smt):
    cfg = lib.Z3_mk_config()
    ctx = lib.Z3_mk_context(cfg)
    lib.Z3_del_config(cfg)
    try:
        out = lib.Z3_eval_smtlib2_string(ctx, smt.encode())
        if out is None:
            raise ValueError("z3 returned no result")
        text = out.decode("utf-8", "replace").strip()
        if not text:
            raise ValueError("z3 returned an empty result")
        return text
    finally:
        lib.Z3_del_context(ctx)


def main():
    data = sys.stdin.buffer.read(MAX_INPUT + 1)
    if len(data) > MAX_INPUT:
        sys.stderr.write("FAIL z3 oracle: input too large\n")
        return 1
    lib = load_z3()
    if lib is None:
        sys.stderr.write("libz3 not found\n")
        return 3
    queries = []
    current = []
    for line in data.decode("utf-8", "replace").splitlines():
        if line == SEPARATOR:
            queries.append("\n".join(current))
            current = []
        else:
            current.append(line)
    if current and "\n".join(current).strip():
        queries.append("\n".join(current))
    for smt in queries:
        if not smt.strip():
            sys.stderr.write("FAIL z3 oracle: empty query\n")
            return 1
        try:
            verdict = check(lib, smt)
        except ValueError as exc:
            sys.stderr.write("FAIL z3 oracle: %s\n" % exc)
            return 1
        first = verdict.splitlines()[0].strip()
        if first not in ("sat", "unsat", "unknown"):
            sys.stderr.write("z3 reply: %s\n" % verdict[:500])
        print(first, flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
