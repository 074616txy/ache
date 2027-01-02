"""Rust -> Ache conversion engine.

Implementation behind the MCP ``convert_library`` tool (language
``rust``, alias ``rs``). Deliberately not a user-facing CLI: agents
call it through the MCP server in ``server.py`` (see docs/mcp.md).

Contract: convert what is provably equivalent, refuse the rest with
per-line diagnostics. Never emit silently-wrong code.

Overflow policy (pinned): release semantics. Plain i64 arithmetic
wraps exactly like Ache int64, and differential_test compiles the
original with ``rustc -O -C overflow-checks=off`` to match. Debug
panic-on-overflow is NOT reproduced; checked_*/saturating_* are
refused rather than approximated. Division/modulo by zero and
i64::MIN / -1 (and % -1) panic in every Rust profile, so they go
through helpers that exit 101 like a Rust panic. Shifts mask the
count (release behavior) through helpers.
"""

import re

KEYWORDS = {
    "as", "async", "await", "break", "const", "continue", "crate",
    "dyn", "else", "enum", "extern", "false", "fn", "for", "if",
    "impl", "in", "let", "loop", "match", "mod", "move", "mut",
    "pub", "ref", "return", "self", "Self", "static", "struct",
    "super", "trait", "true", "type", "unsafe", "use", "where",
    "while",
}
RESERVED = {
    "fn", "let", "mut", "if", "else", "while", "for", "in", "return",
    "break", "continue", "struct", "enum", "match", "true", "false",
    "print", "eprint", "len", "push", "pop", "insert", "remove_at",
    "clear", "truncate", "swap", "slice", "str", "chr", "join",
    "split", "fields", "upper", "lower", "trim", "contains",
    "starts_with", "ends_with", "index_of", "last_index_of",
    "replace", "repeat", "map_new", "map_get", "map_has", "map_set",
    "map_len", "map_keys", "sort", "sort_strings", "reverse", "abs",
    "min", "max", "floor", "ceil", "sqrt", "parse_int",
    "parse_float", "str_float", "byte_at", "exit", "arg",
    "arg_count", "is_nan", "is_inf", "is_finite", "count",
    "pad_left", "pad_right", "trim_chars",
}
RESERVED |= {"read_file", "write_file", "map_remove", "index_of_from", "is_digit", "is_alpha", "is_space", "is_upper", "is_lower", "is_hex_digit", "map_get_or", "to_int", "to_float", "parse_int_or", "parse_float_or", "round", "trunc", "strip_prefix", "strip_suffix", "split_once", "rsplit_once", "trim_start", "trim_end", "lines", "env_get", "env_has", "env_set", "env_unset", "cwd", "chdir", "pid", "append_file", "read_line", "read_stdin", "write_bytes", "make_executable", "now_ms", "monotonic_ms", "sleep_ms", "gcd", "lcm", "clamp", "signum", "pow_int", "capitalize", "is_alnum", "list_dir", "path_join", "path_dir", "path_base", "path_ext", "path_stem", "to_bytes", "from_bytes", "file_exists", "is_dir", "is_file", "file_size", "file_readable", "mkdir", "mkdir_all", "remove_file", "rename_file", "copy_file", "copy", "map_values", "read_bytes", "random_bytes", "remove_dir", "arena_mark", "arena_reset", "arena_promote", "file_mode", "is_symlink", "set_file_mode", "umask_set", "proc_run", "send", "recv", "close", "map", "Option", "Result", "Ok", "Err", "void", "never", "array", "and", "or", "not", "rlimit_get", "rlimit_set", "peak_rss_bytes", "cpu_time_ms", "symlink_create", "fifo_create", "map_get_opt"}
SCALARS = {"i64": "int", "isize": "int", "f64": "float",
           "bool": "bool", "String": "string", "str": "string"}
NARROW = {"i8", "i16", "i32", "i128", "u8", "u16", "u32", "u64",
          "u128", "f32", "char"}


class Diag:
    def __init__(self, line, code, message):
        self.line = line
        self.code = code
        self.message = message

    def as_dict(self):
        return {"line": self.line, "code": self.code,
                "message": self.message}


class Refuse(Exception):
    pass


def ache_str(s):
    out = []
    for ch in s:
        if ch == '"':
            out.append('\\"')
        elif ch == "\\":
            out.append("\\\\")
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\t":
            out.append("\\t")
        elif ch == "\r":
            out.append("\\r")
        else:
            out.append(ch)
    return '"' + "".join(out) + '"'


class Tok:
    __slots__ = ("kind", "val", "line")

    def __init__(self, kind, val, line):
        self.kind = kind
        self.val = val
        self.line = line

    def __repr__(self):
        return "Tok(%s,%r,%d)" % (self.kind, self.val, self.line)


OPS = ["<<=", ">>=", "..=", "...", "::", "->", "=>", "..", "==",
       "!=", "<=", ">=", "&&", "||", "+=", "-=", "*=", "/=", "%=",
       "&=", "|=", "^=", "<<", ">>", "+", "-", "*", "/", "%", "&",
       "|", "^", "!", "<", ">", "=", "(", ")", "[", "]", "{", "}",
       ",", ".", ":", ";", "?", "#", "@", "$"]


def _decode_string(src, i, line, diags):
    """src[i] == '\"'. Returns (text, next_i)."""
    out = []
    i += 1
    while i < len(src):
        c = src[i]
        if c == '"':
            return "".join(out), i + 1
        if c == "\n":
            diags.append(Diag(line, "syntax",
                              "unterminated string literal"))
            return "".join(out), i
        if c == "\\":
            i += 1
            if i >= len(src):
                break
            e = src[i]
            simple = {"n": "\n", "t": "\t", "r": "\r", "\\": "\\",
                      '"': '"', "'": "'", "0": "\0"}
            if e in simple:
                out.append(simple[e])
                i += 1
            elif e == "x":
                hx = src[i + 1:i + 3]
                try:
                    v = int(hx, 16)
                    if v > 0x7F:
                        raise ValueError
                    out.append(chr(v))
                except ValueError:
                    diags.append(Diag(line, "syntax",
                                      "bad \\x escape"))
                    out.append("?")
                i += 3
            elif e == "u" and i + 1 < len(src) and src[i + 1] == "{":
                j = src.find("}", i)
                if j < 0:
                    diags.append(Diag(line, "syntax",
                                      "bad \\u escape"))
                    return "".join(out), len(src)
                try:
                    v = int(src[i + 2:j].replace("_", ""), 16)
                    if v > 0x10FFFF or 0xD800 <= v <= 0xDFFF:
                        raise ValueError
                    out.append(chr(v))
                except (ValueError, OverflowError):
                    diags.append(Diag(line, "syntax",
                                      "bad \\u escape"))
                    out.append("?")
                i = j + 1
            elif e == "\n":
                # line continuation: skip following whitespace
                i += 1
                while i < len(src) and src[i] in " \t\r\n":
                    i += 1
            else:
                diags.append(Diag(line, "syntax",
                                  "unknown escape \\%s" % e))
                out.append(e)
                i += 1
        else:
            out.append(c)
            i += 1
    diags.append(Diag(line, "syntax", "unterminated string literal"))
    return "".join(out), i


def tokenize(src, diags):
    toks = []
    i = 0
    line = 1
    n = len(src)
    while i < n:
        c = src[i]
        if c == "\n":
            line += 1
            i += 1
            continue
        if c in " \t\r":
            i += 1
            continue
        if src.startswith("//", i):
            while i < n and src[i] != "\n":
                i += 1
            continue
        if src.startswith("/*", i):
            depth = 1
            i += 2
            while i < n and depth:
                if src.startswith("/*", i):
                    depth += 1
                    i += 2
                elif src.startswith("*/", i):
                    depth -= 1
                    i += 2
                else:
                    if src[i] == "\n":
                        line += 1
                    i += 1
            if depth:
                diags.append(Diag(line, "syntax",
                                  "unterminated block comment"))
            continue
        # raw string r"..." r#"..."# ; byte strings are refused
        m = re.match(r'(br|r)(#+)"', src[i:])
        if m and (i == 0 or not (src[i - 1].isalnum()
                                 or src[i - 1] == "_")):
            hashes = m.group(2)
            start = i + len(m.group(0))
            end = src.find('"' + hashes, start)
            if end < 0:
                diags.append(Diag(line, "syntax",
                                  "unterminated raw string"))
                break
            text = src[start:end]
            if m.group(1) == "br":
                diags.append(Diag(line, "unsupported",
                                  "byte strings are not "
                                  "converted; use a &str"))
            toks.append(Tok("str", text, line))
            line += text.count("\n")
            i = end + 1 + len(hashes)
            continue
        if src.startswith('br"', i) and (i == 0 or not (
                src[i - 1].isalnum() or src[i - 1] == "_")):
            end = src.find('"', i + 3)
            if end < 0:
                diags.append(Diag(line, "syntax",
                                  "unterminated raw string"))
                break
            diags.append(Diag(line, "unsupported",
                              "byte strings are not converted; "
                              "use a &str"))
            toks.append(Tok("str", src[i + 3:end], line))
            i = end + 1
            continue
        if c == "r" and i + 1 < n and src[i + 1] == '"':
            end = src.find('"', i + 2)
            if end < 0:
                diags.append(Diag(line, "syntax",
                                  "unterminated raw string"))
                break
            toks.append(Tok("str", src[i + 2:end], line))
            i = end + 1
            continue
        if c == "b" and i + 1 < n and src[i + 1] == '"':
            text, i2 = _decode_string(src, i + 1, line, diags)
            diags.append(Diag(line, "unsupported",
                              "byte strings are not converted; "
                              "use a &str"))
            toks.append(Tok("str", text, line))
            i = i2
            continue
        if c == '"':
            text, i2 = _decode_string(src, i, line, diags)
            toks.append(Tok("str", text, line))
            i = i2
            continue
        if c == "'":
            # lifetime 'a / 'static, or char literal 'a' / b'a'
            if i + 1 < n and ord(src[i + 1]) > 127 \
                    and (src[i + 1].isalpha()
                         or src[i + 1] == "_"):
                # 'é could be a lifetime or a char literal;
                # either way it is refused below (char) or
                # here (lifetime), never a crash. A closing
                # quote makes it a char literal.
                j = i + 1
                while j < n and (src[j].isalnum()
                                 or src[j] == "_"):
                    j += 1
                if not (j < n and src[j] == "'"
                        and j == i + 2):
                    diags.append(Diag(
                        line, "unsupported",
                        "non-ASCII identifiers are not "
                        "converted; rename it to ASCII"))
                    toks.append(Tok("lifetime",
                                    src[i:j], line))
                    i = j
                    continue
            m = re.match(r"'([A-Za-z_][A-Za-z0-9_]*)", src[i:])
            if m and not src.startswith("'", i + 1 + len(m.group(1))):
                toks.append(Tok("lifetime", "'" + m.group(1), line))
                i += 1 + len(m.group(1))
                continue
            # char literal
            j = i + 1
            if j < n and src[j] == "\\":
                esc = src[j + 1:j + 2]
                simple = {"n": "\n", "t": "\t", "r": "\r",
                          "\\": "\\", "'": "'", '"': '"', "0": "\0"}
                if esc == "x":
                    try:
                        val = chr(int(src[j + 2:j + 4], 16))
                    except ValueError:
                        val = "?"
                    j += 4
                elif esc == "u":
                    k = src.find("}", j)
                    try:
                        val = chr(int(src[j + 3:k].replace("_", ""),
                                      16))
                    except (ValueError, OverflowError):
                        val = "?"
                    j = k + 1
                else:
                    val = simple.get(esc, esc)
                    j += 2
            elif j < n:
                val = src[j]
                j += 1
            else:
                val = "?"
            if j < n and src[j] == "'":
                j += 1
            else:
                diags.append(Diag(line, "syntax",
                                  "unterminated char literal"))
            toks.append(Tok("char", val, line))
            i = j
            continue
        if c == "b" and i + 1 < n and src[i + 1] == "'":
            # byte literal b'a'
            j = i + 2
            if j < n and src[j] == "\\":
                esc = src[j + 1:j + 2]
                simple = {"n": 10, "t": 9, "r": 13, "\\": 92,
                          "'": 39, '"': 34, "0": 0}
                if esc == "x":
                    try:
                        val = int(src[j + 2:j + 4], 16)
                    except ValueError:
                        val = 0
                    j += 4
                else:
                    val = simple.get(esc, ord(esc) if esc else 0)
                    j += 2
            elif j < n:
                val = ord(src[j])
                j += 1
            else:
                val = 0
            if j < n and src[j] == "'":
                j += 1
            toks.append(Tok("byte", val, line))
            i = j
            continue
        if "0" <= c <= "9":
            m = re.match(
                r"(0[xX][0-9a-fA-F_]+|0[oO][0-7_]+|0[bB][01_]+|"
                r"[0-9][0-9_]*(?:\.[0-9][0-9_]*)?"
                r"(?:[eE][+-]?[0-9][0-9_]*)?)"
                r"(i64|i32|i16|i8|i128|isize|u64|u32|u16|u8|u128|"
                r"usize|f64|f32)?", src[i:])
            text = m.group(1)
            suffix = m.group(2) or ""
            # 1.method() / 1..10 : the regex may eat "1." -- it
            # requires digits after '.', so "1..10" stops at "1".
            toks.append(Tok("num", (text, suffix), line))
            i += len(m.group(0))
            continue
        if c.isalpha() or c == "_":
            if ord(c) > 127:
                # Rust allows Unicode identifiers; Ache names
                # are ASCII, so refuse cleanly instead of
                # crashing on the ASCII-only regex below.
                j = i
                while j < n and (src[j].isalnum()
                                 or src[j] == "_"):
                    j += 1
                diags.append(Diag(
                    line, "unsupported",
                    "non-ASCII identifiers are not converted; "
                    "rename %s to ASCII" % src[i:j]))
                toks.append(Tok("id", src[i:j], line))
                i = j
                continue
            m = re.match(r"r#([A-Za-z_][A-Za-z0-9_]*)|"
                         r"([A-Za-z_][A-Za-z0-9_]*)", src[i:])
            name = m.group(1) or m.group(2)
            j = i + len(m.group(0))
            if j < n and ord(src[j]) > 127 \
                    and (src[j].isalnum() or src[j] == "_"):
                # café: one identifier, not caf + é
                while j < n and (src[j].isalnum()
                                 or src[j] == "_"):
                    j += 1
                diags.append(Diag(
                    line, "unsupported",
                    "non-ASCII identifiers are not converted; "
                    "rename %s to ASCII" % src[i:j]))
                toks.append(Tok("id", src[i:j], line))
                i = j
                continue
            toks.append(Tok("id", name, line))
            i = j
            continue
        matched = False
        for op in OPS:
            if src.startswith(op, i):
                toks.append(Tok("op", op, line))
                i += len(op)
                matched = True
                break
        if not matched:
            diags.append(Diag(line, "syntax",
                              "unexpected character %r" % c))
            i += 1
    toks.append(Tok("eof", "", line))
    return toks


def node(kind, line, **kw):
    d = {"kind": kind, "line": line}
    d.update(kw)
    return d


class Parser:
    def __init__(self, toks, diags):
        self.toks = toks
        self.i = 0
        self.diags = diags
        self.no_struct_lit = 0

    def peek(self, k=0):
        j = min(self.i + k, len(self.toks) - 1)
        return self.toks[j]

    def next(self):
        t = self.toks[self.i]
        if self.i < len(self.toks) - 1:
            self.i += 1
        return t

    def at(self, val):
        return self.peek().val == val

    def accept(self, val):
        if self.at(val):
            self.next()
            return True
        return False

    def fail(self, line, code, message):
        self.diags.append(Diag(line, code, message))
        raise Refuse()

    def expect(self, val):
        t = self.next()
        if t.val != val:
            self.fail(t.line, "syntax",
                      "expected %r, got %r" % (val, t.val))
        return t

    def expect_id(self):
        t = self.next()
        if t.kind != "id":
            self.fail(t.line, "syntax",
                      "expected a name, got %r" % (t.val,))
        return t

    def at_gt(self):
        return self.peek().val in (">", ">=", ">>", ">>=")

    def expect_gt(self):
        # Vec<i64>= lexes the close bracket and '=' as one
        # token; split it back apart in type context.
        t = self.peek()
        if t.val == ">":
            self.next()
            return
        rest = {">=": "=", ">>": ">", ">>=": ">="}.get(t.val)
        if rest is None:
            self.fail(t.line, "syntax",
                      "expected '>', got %r" % (t.val,))
        self.toks[self.i] = Tok("op", ">", t.line)
        self.toks.insert(self.i + 1, Tok("op", rest, t.line))
        self.next()

    def check_stmt_attrs(self, attrs):
        for name, inner, line in attrs:
            if name not in ("allow", "warn", "doc"):
                self.fail(line, "unsupported",
                          "attribute #[%s] is not converted"
                          % name)

    # ---------- types ----------
    def parse_type(self):
        t = self.peek()
        if t.val == "&":
            self.next()
            if self.peek().kind == "lifetime":
                self.next()
            mut = self.accept("mut")
            inner = self.parse_type()
            return ("ref", inner, mut, t.line)
        if t.val == "(":
            self.next()
            if self.accept(")"):
                return ("unit", t.line)
            first = self.parse_type()
            if self.accept(","):
                while not self.at(")"):
                    self.parse_type()
                    if not self.accept(","):
                        break
                self.expect(")")
                return ("tuple", t.line)
            self.expect(")")
            return first
        if t.val == "[":
            self.next()
            inner = self.parse_type()
            if self.accept(";"):
                # fixed array [T; N]
                depth = 0
                while not (self.at("]") and depth == 0):
                    if self.peek().kind == "eof":
                        break
                    if self.peek().val in ("[", "("):
                        depth += 1
                    elif self.peek().val in ("]", ")"):
                        depth -= 1
                    self.next()
                self.expect("]")
                return ("array", inner, t.line)
            self.expect("]")
            return ("slice", inner, t.line)
        if t.val == "dyn" or t.val == "impl":
            self.next()
            # skip trait path + bounds
            while self.peek().kind == "id" or self.at("::") \
                    or self.at("+"):
                self.next()
            return ("dyn", t.line)
        if t.val == "fn":
            self.fail(t.line, "unsupported-type",
                      "function pointer types are not converted")
        if t.kind == "lifetime":
            self.fail(t.line, "unsupported",
                      "lifetimes are not converted; pass an owned "
                      "String or a plain &str parameter")
        if t.kind != "id":
            self.fail(t.line, "syntax",
                      "expected a type, got %r" % (t.val,))
        # path type A::B::C<...>
        parts = [self.next().val]
        while self.at("::") and self.peek(1).kind == "id":
            self.next()
            parts.append(self.next().val)
        args = []
        if self.at("<"):
            self.next()
            while not self.at_gt():
                if self.peek().kind == "lifetime":
                    lt = self.next()
                    self.fail(lt.line, "unsupported",
                              "lifetimes are not converted")
                args.append(self.parse_type())
                if not self.accept(","):
                    break
            self.expect_gt()
        return ("named", parts, args, t.line)

    # ---------- expressions ----------
    def parse_expr(self):
        return self.parse_assign()

    def parse_assign(self):
        lhs = self.parse_or()
        t = self.peek()
        if t.val in ("=", "+=", "-=", "*=", "/=", "%=", "&=", "|=",
                     "^=", "<<=", ">>="):
            self.next()
            rhs = self.parse_assign()
            return node("assign", t.line, op=t.val, lhs=lhs, rhs=rhs)
        return lhs

    def _binlevel(self, sub, ops):
        left = sub()
        while self.peek().val in ops:
            t = self.next()
            right = sub()
            left = node("bin", t.line, op=t.val, left=left,
                        right=right)
        return left

    def parse_or(self):
        return self._binlevel(self.parse_and, ("||",))

    def parse_and(self):
        return self._binlevel(self.parse_cmp, ("&&",))

    def parse_cmp(self):
        left = self.parse_bitor()
        while self.peek().val in ("==", "!=", "<", "<=", ">", ">="):
            t = self.next()
            right = self.parse_bitor()
            left = node("bin", t.line, op=t.val, left=left,
                        right=right)
        return left

    def parse_bitor(self):
        return self._binlevel(self.parse_bitxor, ("|",))

    def parse_bitxor(self):
        return self._binlevel(self.parse_bitand, ("^",))

    def parse_bitand(self):
        return self._binlevel(self.parse_shift, ("&",))

    def parse_shift(self):
        return self._binlevel(self.parse_add, ("<<", ">>"))

    def parse_add(self):
        return self._binlevel(self.parse_mul, ("+", "-"))

    def parse_mul(self):
        return self._binlevel(self.parse_cast, ("*", "/", "%"))

    def parse_cast(self):
        e = self.parse_unary()
        while self.at("as"):
            t = self.next()
            ty = self.parse_type()
            e = node("cast", t.line, expr=e, ty=ty)
        return e

    def parse_unary(self):
        t = self.peek()
        if t.kind == "op" and t.val in ("-", "!", "*"):
            self.next()
            e = self.parse_unary()
            return node("unary", t.line, op=t.val, expr=e)
        if t.val == "&":
            self.next()
            mut = self.accept("mut")
            e = self.parse_unary()
            return node("ref", t.line, mut=mut, expr=e)
        return self.parse_postfix()

    def parse_postfix(self):
        e = self.parse_primary()
        while True:
            t = self.peek()
            if t.val == ".":
                # tuple field .0 lexes as num? "p.0": '.' then num
                nxt = self.peek(1)
                if nxt.kind == "num" and "." not in nxt.val[0] \
                        and "e" not in nxt.val[0].lower():
                    self.next()
                    self.next()
                    e = node("field", t.line, obj=e,
                             name="f" + nxt.val[0])
                    continue
                if nxt.kind != "id":
                    break
                self.next()
                name = self.next()
                if self.at("::"):
                    # turbofish method::<T>(...)
                    self.fail(name.line, "unsupported",
                              "turbofish generics are not "
                              "converted")
                if self.at("("):
                    args = self.parse_args()
                    e = node("method", name.line, obj=e,
                             name=name.val, args=args)
                else:
                    e = node("field", name.line, obj=e,
                             name=name.val)
                continue
            if t.val == "(":
                args = self.parse_args()
                e = node("call", t.line, fn=e, args=args)
                continue
            if t.val == "[":
                self.next()
                self.no_struct_lit += 1
                idx = self.parse_expr()
                # range index a[lo..hi]
                if self.at("..") or self.at("..="):
                    op = self.next()
                    hi = None
                    if not self.at("]"):
                        hi = self.parse_expr()
                    self.no_struct_lit -= 1
                    self.expect("]")
                    e = node("sliceidx", t.line, obj=e, lo=idx,
                             hi=hi, inclusive=(op.val == "..="))
                    continue
                self.no_struct_lit -= 1
                self.expect("]")
                e = node("index", t.line, obj=e, idx=idx)
                continue
            if t.val == "?":
                self.fail(t.line, "unsupported",
                          "the ? operator is not converted; match "
                          "on the value explicitly")
            break
        return e

    def parse_args(self):
        self.expect("(")
        args = []
        while not self.at(")"):
            args.append(self.parse_expr())
            if not self.accept(","):
                break
        self.expect(")")
        return args

    def parse_block(self):
        """{ stmts; tail? } -> node block"""
        t = self.expect("{")
        stmts = []
        tail = None
        while not self.at("}"):
            if self.peek().kind == "eof":
                self.fail(t.line, "syntax", "unterminated block")
            s = self.parse_stmt()
            if s["kind"] == "tail":
                tail = s["expr"]
                break
            stmts.append(s)
        self.expect("}")
        return node("block", t.line, stmts=stmts, tail=tail)

    def parse_stmt(self):
        t = self.peek()
        # attributes on statements: refuse (except allow)
        if t.val == "#":
            self.check_stmt_attrs(self.parse_attrs())
            return self.parse_stmt()
        if t.val == "let":
            self.next()
            mut = self.accept("mut")
            nt = self.peek()
            if nt.val == "(":
                self.parse_pattern()
                self.fail(nt.line, "unsupported",
                          "tuple destructuring is not converted; "
                          "return a struct and read its fields")
            if nt.val == "_":
                self.next()
                name = "_"
            else:
                name = self.expect_id().val
            ty = None
            if self.accept(":"):
                ty = self.parse_type()
            if self.at("else"):
                self.fail(t.line, "unsupported",
                          "let-else is not converted")
            self.expect("=")
            init = self.parse_expr()
            self.expect(";")
            return node("let", t.line, mut=mut, name=name, ty=ty,
                        init=init)
        if t.val == "return":
            self.next()
            if self.accept(";"):
                return node("return", t.line, expr=None)
            if self.at("}"):
                return node("return", t.line, expr=None)
            e = self.parse_expr()
            self.accept(";")
            return node("return", t.line, expr=e)
        if t.val == "break":
            self.next()
            if self.peek().kind == "lifetime":
                self.fail(t.line, "unsupported",
                          "labeled break/continue is not converted")
            if self.accept(";") or self.at("}"):
                return node("break", t.line, expr=None)
            e = self.parse_expr()
            self.accept(";")
            return node("break", t.line, expr=e)
        if t.val == "continue":
            self.next()
            if self.peek().kind == "lifetime":
                self.fail(t.line, "unsupported",
                          "labeled break/continue is not converted")
            self.expect(";")
            return node("continue", t.line)
        if t.val in ("struct", "enum", "fn", "impl", "trait",
                     "mod", "type", "const", "static", "use"):
            self.fail(t.line, "unsupported",
                      "nested %s items are not converted; move it "
                      "to the top level" % (t.val,))
        if t.val == ";":
            self.next()
            return node("empty", t.line)
        # expression statement or tail
        e = self.parse_expr()
        if self.accept(";"):
            return node("exprstmt", t.line, expr=e)
        # block-like exprs (if/match/loop/while/for/block) need
        # no semicolon in statement position; if/loop/match/block
        # can also be the tail value
        if e["kind"] in ("while", "for"):
            return node("exprstmt", t.line, expr=e)
        if self.at("}"):
            return node("tail", t.line, expr=e)
        if e["kind"] in ("if", "match", "loop", "block",
                         "iflet"):
            return node("exprstmt", t.line, expr=e)
        if e["kind"] == "macro" and e.get("delim") == "{":
            # println!{...} as a statement needs no ';'
            return node("exprstmt", t.line, expr=e)
        self.fail(self.peek().line, "syntax",
                  "expected ';', got %r" % (self.peek().val,))

    def parse_attrs(self):
        attrs = []
        while self.at("#"):
            t = self.next()
            inner_attr = self.accept("!")
            self.expect("[")
            # collect tokens until matching ]
            depth = 1
            toks = []
            while depth:
                tk = self.next()
                if tk.kind == "eof":
                    self.fail(t.line, "syntax",
                              "unterminated attribute")
                if tk.val == "[":
                    depth += 1
                elif tk.val == "]":
                    depth -= 1
                    if depth == 0:
                        break
                toks.append(tk)
            name = toks[0].val if toks else ""
            if inner_attr:
                name = "!" + name
            inner = [x.val for x in toks[1:]
                     if x.kind == "id"]
            attrs.append((name, inner, t.line))
        return attrs

    def parse_primary(self):
        t = self.peek()
        if t.kind == "num":
            self.next()
            text, suffix = t.val
            return node("num", t.line, text=text, suffix=suffix)
        if t.kind == "str":
            self.next()
            if "\0" in t.val:
                self.fail(t.line, "string-nul",
                          "strings containing NUL are not converted")
            return node("str", t.line, value=t.val)
        if t.kind == "char":
            self.next()
            return node("char", t.line, value=t.val)
        if t.kind == "byte":
            self.next()
            return node("byte", t.line, value=t.val)
        if t.kind == "id" and t.val in ("true", "false"):
            self.next()
            return node("bool", t.line, value=(t.val == "true"))
        if t.val == "(":
            self.next()
            if self.accept(")"):
                return node("unit", t.line)
            e = self.parse_expr()
            if self.at("..") or self.at("..="):
                op = self.next()
                hi = self.parse_expr()
                self.expect(")")
                return node("range", t.line, lo=e, hi=hi,
                            inclusive=(op.val == "..="))
            if self.accept(","):
                # tuple literal: parse rest, refuse at emit
                elems = [e]
                while not self.at(")"):
                    elems.append(self.parse_expr())
                    if not self.accept(","):
                        break
                self.expect(")")
                return node("tuple", t.line, elems=elems)
            self.expect(")")
            return e
        if t.val == "[":
            self.next()
            elems = []
            if not self.at("]"):
                first = self.parse_expr()
                if self.accept(";"):
                    cnt = self.parse_expr()
                    self.expect("]")
                    return node("arrayrepeat", t.line, elem=first,
                                count=cnt)
                elems.append(first)
                while self.accept(","):
                    if self.at("]"):
                        break
                    elems.append(self.parse_expr())
            self.expect("]")
            return node("arraylit", t.line, elems=elems)
        if t.val == "{":
            return self.parse_block()
        if t.val == "if":
            return self.parse_if()
        if t.val == "match":
            return self.parse_match()
        if t.val == "loop":
            self.next()
            if self.peek().kind == "lifetime":
                self.fail(t.line, "unsupported",
                          "labeled loops are not converted")
            body = self.parse_block()
            return node("loop", t.line, body=body)
        if t.val == "while":
            self.next()
            if self.at("let"):
                self.fail(t.line, "unsupported",
                          "while let is not converted; match "
                          "explicitly")
            self.no_struct_lit += 1
            cond = self.parse_expr()
            self.no_struct_lit -= 1
            body = self.parse_block()
            return node("while", t.line, cond=cond, body=body)
        if t.val == "for":
            self.next()
            pat = self.parse_pattern()
            self.expect("in")
            self.no_struct_lit += 1
            it = self.parse_expr()
            # range lo..hi / lo..=hi (parse_expr stops at ..)
            if self.at("..") or self.at("..="):
                op = self.next()
                hi = self.parse_expr()
                it = node("range", op.line, lo=it, hi=hi,
                          inclusive=(op.val == "..="))
            self.no_struct_lit -= 1
            body = self.parse_block()
            return node("for", t.line, pat=pat, iter=it, body=body)
        if t.val == "move" or t.val in ("|", "||"):
            self.fail(t.line, "unsupported",
                      "closures are not converted; lift it to a "
                      "top-level fn")
        if t.val == "unsafe" or t.val == "async":
            self.fail(t.line, "unsupported",
                      "%s code is not converted" % (t.val,))
        if t.kind == "id":
            # path: a::b::c, macro name!(...), struct literal
            parts = [self.next().val]
            while self.at("::"):
                nxt = self.peek(1)
                if nxt.kind == "id":
                    self.next()
                    parts.append(self.next().val)
                elif nxt.val == "<":
                    self.fail(t.line, "unsupported",
                              "turbofish generics are not "
                              "converted")
                else:
                    break
            if self.at("!"):
                self.next()
                return self.parse_macro(t, parts)
            if self.at("{") and self.no_struct_lit == 0 \
                    and len(parts) >= 1:
                # struct literal Name { f: v, ..base } -- only
                # when followed by field pattern; peek ahead
                save = self.i
                self.next()
                fields = []
                base = None
                ok = True
                while not self.at("}"):
                    if self.at(".."):
                        self.next()
                        base = self.parse_expr()
                        break
                    ft = self.peek()
                    if ft.kind != "id":
                        ok = False
                        break
                    self.next()
                    if self.accept(":"):
                        val = self.parse_expr()
                    else:
                        val = node("path", ft.line, parts=[ft.val])
                    fields.append((ft.val, val, ft.line))
                    if not self.accept(","):
                        break
                if ok and self.at("}"):
                    self.next()
                    return node("structlit", t.line, parts=parts,
                                fields=fields, base=base)
                self.i = save
            return node("path", t.line, parts=parts)
        self.fail(t.line, "syntax",
                  "unexpected %r in expression" % (t.val,))

    def parse_macro(self, t, parts):
        name = parts[-1]
        # Macro delimiters are interchangeable in Rust:
        # println!{...}, vec!{1, 2} and format![...] carry
        # the same contents as the parenthesised form.
        # Parse the contents for every delimiter; dropping
        # brace-delimited arguments would silently emit a
        # different program.
        closers = {"(": ")", "[": "]", "{": "}"}
        if self.peek().val not in closers:
            self.fail(t.line, "syntax", "bad macro invocation")
        delim = self.next().val
        closer = closers[delim]
        elems = []
        repeat = None
        if not self.at(closer):
            # named arg name = expr (format!)
            def one_arg():
                if self.peek().kind == "id" \
                        and self.peek(1).val == "=":
                    nm = self.next().val
                    self.next()
                    return node("namedarg", t.line, name=nm,
                                expr=self.parse_expr())
                return self.parse_expr()
            first = one_arg()
            if self.accept(";"):
                cnt = self.parse_expr()
                repeat = (first, cnt)
            else:
                elems.append(first)
                while self.accept(","):
                    if self.at(closer):
                        break
                    elems.append(one_arg())
        self.expect(closer)
        if repeat is not None and name != "vec":
            self.fail(t.line, "unsupported",
                      "macro %s! with a repeat is not converted"
                      % name)
        return node("macro", t.line, name=name, parts=parts,
                    elems=elems, repeat=repeat, args=elems,
                    delim=delim)

    def parse_if(self):
        t = self.expect("if")
        if self.at("let"):
            # if let Pat = expr { } else { }
            self.next()
            pat = self.parse_pattern()
            self.expect("=")
            self.no_struct_lit += 1
            scrut = self.parse_expr()
            self.no_struct_lit -= 1
            then = self.parse_block()
            els = None
            if self.accept("else"):
                if self.at("if"):
                    els = self.parse_if()
                else:
                    els = self.parse_block()
            return node("iflet", t.line, pat=pat, scrut=scrut,
                        then=then, els=els)
        self.no_struct_lit += 1
        cond = self.parse_expr()
        self.no_struct_lit -= 1
        then = self.parse_block()
        els = None
        if self.accept("else"):
            if self.at("if"):
                els = self.parse_if()
            else:
                els = self.parse_block()
        return node("if", t.line, cond=cond, then=then, els=els)

    def parse_pattern(self):
        t = self.peek()
        if t.val == "_":
            self.next()
            return node("pwild", t.line)
        if t.val == "&":
            self.next()
            self.accept("mut")
            inner = self.parse_pattern()
            return node("pref", t.line, inner=inner)
        if t.val in ("ref", "mut"):
            self.fail(t.line, "unsupported",
                      "ref/mut patterns are not converted; match "
                      "on the whole value")
        if t.val == "(":
            self.next()
            elems = []
            while not self.at(")"):
                elems.append(self.parse_pattern())
                if not self.accept(","):
                    break
            self.expect(")")
            return node("ptuple", t.line, elems=elems)
        if t.kind == "num" or t.kind == "str" or t.kind == "char" \
                or t.val in ("true", "false") or t.val == "-":
            neg = False
            if t.val == "-":
                self.next()
                neg = True
                t = self.peek()
            self.next()
            lit = node("plit", t.line, tok=t, neg=neg)
            if self.at("..") or self.at("..="):
                self.fail(t.line, "unsupported",
                          "range patterns are not converted; match "
                          "on the whole value")
            return lit
        if t.kind == "id":
            parts = [self.next().val]
            while self.at("::") and self.peek(1).kind == "id":
                self.next()
                parts.append(self.next().val)
            if self.at("("):
                self.next()
                binders = []
                while not self.at(")"):
                    binders.append(self.parse_pattern())
                    if not self.accept(","):
                        break
                self.expect(")")
                return node("pvariant", t.line, parts=parts,
                            binders=binders)
            if self.at("{"):
                self.fail(t.line, "unsupported",
                          "struct patterns are not converted; "
                          "match on the whole value")
            if len(parts) == 1:
                return node("pbind", t.line, name=parts[0])
            return node("pvariant", t.line, parts=parts,
                        binders=None)
        self.fail(t.line, "syntax",
                  "unexpected %r in pattern" % (t.val,))

    def parse_match(self):
        t = self.expect("match")
        self.no_struct_lit += 1
        scrut = self.parse_expr()
        self.no_struct_lit -= 1
        self.expect("{")
        arms = []
        while not self.at("}"):
            if self.at("#"):
                self.check_stmt_attrs(self.parse_attrs())
            pat = self.parse_pattern()
            # or-pattern
            pats = [pat]
            while self.at("|"):
                self.next()
                pats.append(self.parse_pattern())
            if self.at("if"):
                self.fail(self.peek().line, "unsupported",
                          "match guards are not converted; match "
                          "on the whole value")
            if self.at("@"):
                self.fail(self.peek().line, "unsupported",
                          "@ bindings are not converted")
            self.expect("=>")
            if self.at("{"):
                body = self.parse_block()
                self.accept(",")
            else:
                body = self.parse_expr()
                self.accept(",")
            arms.append(node("arm", pat["line"], pats=pats,
                             body=body))
        self.expect("}")
        return node("match", t.line, scrut=scrut, arms=arms)


HELPERS = {
    "rs_bool_str": [
        "fn rs_bool_str(b: bool) -> string {",
        "    if b { return \"true\" }",
        "    return \"false\"",
        "}",
        "",
    ],
    # Rust Display float: shortest digits, always positional,
    # no trailing .0, inf/-inf/NaN.
    "rs_ftoa": [
        "fn rs_ftoa(x: float) -> string {",
        "    if is_nan(x) { return \"NaN\" }",
        "    if is_inf(x) {",
        "        if x < 0.0 { return \"-inf\" }",
        "        return \"inf\"",
        "    }",
        "    if x == 0.0 {",
        "        if 1.0 / x < 0.0 { return \"-0\" }",
        "        return \"0\"",
        "    }",
        "    let s = str_float(x)",
        "    let mut neg = false",
        "    let mut body = s",
        "    if starts_with(s, \"-\") {",
        "        neg = true",
        "        body = slice(s, 1, len(s))",
        "    }",
        "    let mut digits = \"\"",
        "    let mut exp = 0",
        "    let epos = index_of(body, \"e\")",
        "    if epos >= 0 {",
        "        let mant = slice(body, 0, epos)",
        "        exp = parse_int(slice(body, epos + 1, len(body)))",
        "        let dot = index_of(mant, \".\")",
        "        if dot >= 0 {",
        "            digits = slice(mant, 0, dot) + slice(mant, dot + 1, len(mant))",
        "        } else {",
        "            digits = mant",
        "        }",
        "    } else {",
        "        let dot = index_of(body, \".\")",
        "        let intpart = slice(body, 0, dot)",
        "        let frac = slice(body, dot + 1, len(body))",
        "        if intpart != \"0\" {",
        "            exp = len(intpart) - 1",
        "            digits = intpart + frac",
        "        } else {",
        "            let mut z = 0",
        "            while z < len(frac) && byte_at(frac, z) == 48 {",
        "                z += 1",
        "            }",
        "            exp = -z - 1",
        "            digits = slice(frac, z, len(frac))",
        "        }",
        "    }",
        "    while len(digits) > 1 && byte_at(digits, len(digits) - 1) == 48 {",
        "        digits = slice(digits, 0, len(digits) - 1)",
        "    }",
        "    let mut out = \"\"",
        "    if neg { out = \"-\" }",
        "    if exp >= 0 {",
        "        if len(digits) > exp + 1 {",
        "            out += slice(digits, 0, exp + 1) + \".\" + slice(digits, exp + 1, len(digits))",
        "        } else {",
        "            out += digits + repeat(\"0\", exp + 1 - len(digits))",
        "        }",
        "        return out",
        "    }",
        "    out += \"0.\" + repeat(\"0\", -exp - 1) + digits",
        "    return out",
        "}",
        "",
    ],
    # Rust Debug float: like Display but keeps .0 and uses
    # exponent form outside [1e-4, 1e16).
    "rs_ftoa_debug": [
        "fn rs_ftoa_debug(x: float) -> string {",
        "    if is_nan(x) { return \"NaN\" }",
        "    if is_inf(x) {",
        "        if x < 0.0 { return \"-inf\" }",
        "        return \"inf\"",
        "    }",
        "    let s = str_float(x)",
        "    let epos = index_of(s, \"e\")",
        "    if epos < 0 { return s }",
        "    let mant = slice(s, 0, epos)",
        "    let exp = parse_int(slice(s, epos + 1, len(s)))",
        "    return mant + \"e\" + str(exp)",
        "}",
        "",
    ],
    # Exact {:.places} fixed formatting: round-half-even on the
    # exact binary value, via big-integer digit arrays (inline,
    # arrays cannot cross function boundaries).
    "rs_fixed": [
        "fn rs_fixed(x: float, places: int) -> string {",
        "    if is_nan(x) { return \"NaN\" }",
        "    if is_inf(x) {",
        "        if x < 0.0 { return \"-inf\" }",
        "        return \"inf\"",
        "    }",
        "    let mut neg = false",
        "    let mut v = x",
        "    if x < 0.0 || (x == 0.0 && 1.0 / x < 0.0) {",
        "        neg = true",
        "        v = 0.0 - x",
        "    }",
        "    let mut m = v",
        "    let mut e = 0",
        "    if m != 0.0 {",
        "        while m >= 9007199254740992.0 {",
        "            m = m / 2.0",
        "            e += 1",
        "        }",
        "        while m < 4503599627370496.0 {",
        "            m = m * 2.0",
        "            e -= 1",
        "        }",
        "    }",
        "    let mut digs = [0]",
        "    truncate(digs, 0)",
        "    let mut mm = m",
        "    if mm == 0.0 { push(digs, 0) }",
        "    while mm >= 1.0 {",
        "        let q = floor(mm / 10.0)",
        "        let mut r = mm - q * 10.0",
        "        if r >= 10.0 { r = r - 10.0 }",
        "        if r < 0.0 { r = r + 10.0 }",
        "        push(digs, rs_f64_to_i64(r))",
        "        mm = floor((mm - r) / 10.0)",
        "    }",
        "    let mut p = 0",
        "    while p < places {",
        "        let mut carry = 0",
        "        let mut i = 0",
        "        while i < len(digs) {",
        "            let vv = digs[i] * 10 + carry",
        "            digs[i] = vv % 10",
        "            carry = vv / 10",
        "            i += 1",
        "        }",
        "        while carry > 0 {",
        "            push(digs, carry % 10)",
        "            carry = carry / 10",
        "        }",
        "        p += 1",
        "    }",
        "    let mut rem_half = false",
        "    let mut rem_more = false",
        "    if e >= 0 {",
        "        let mut k = 0",
        "        while k < e {",
        "            let mut carry = 0",
        "            let mut i = 0",
        "            while i < len(digs) {",
        "                let vv = digs[i] * 2 + carry",
        "                digs[i] = vv % 10",
        "                carry = vv / 10",
        "                i += 1",
        "            }",
        "            while carry > 0 {",
        "                push(digs, carry % 10)",
        "                carry = carry / 10",
        "            }",
        "            k += 1",
        "        }",
        "    } else {",
        "        let mut k = 0",
        "        while k < 0 - e {",
        "            let mut rem = 0",
        "            let mut i = len(digs) - 1",
        "            while i >= 0 {",
        "                let cur = rem * 10 + digs[i]",
        "                digs[i] = cur / 2",
        "                rem = cur % 2",
        "                i -= 1",
        "            }",
        "            if k == 0 - e - 1 {",
        "                if rem == 1 { rem_half = true }",
        "            } else {",
        "                if rem == 1 { rem_more = true }",
        "            }",
        "            k += 1",
        "        }",
        "        let mut up = false",
        "        if rem_more && rem_half { up = true }",
        "        if rem_half && !rem_more {",
        "            if digs[0] % 2 == 1 { up = true }",
        "        }",
        "        if up {",
        "            let mut carry = 1",
        "            let mut i = 0",
        "            while carry > 0 {",
        "                if i >= len(digs) { push(digs, 0) }",
        "                let vv = digs[i] + carry",
        "                digs[i] = vv % 10",
        "                carry = vv / 10",
        "                i += 1",
        "            }",
        "        }",
        "    }",
        "    while len(digs) > 1 && digs[len(digs) - 1] == 0 {",
        "        let last = pop(digs)",
        "    }",
        "    let mut out = \"\"",
        "    if neg { out = \"-\" }",
        "    if len(digs) <= places {",
        "        out += \"0\"",
        "    } else {",
        "        let mut i = len(digs) - 1",
        "        while i >= places {",
        "            out += chr(48 + digs[i])",
        "            i -= 1",
        "        }",
        "    }",
        "    if places > 0 {",
        "        out += \".\"",
        "        let mut j = places - 1",
        "        while j >= 0 {",
        "            if j < len(digs) {",
        "                out += chr(48 + digs[j])",
        "            } else {",
        "                out += \"0\"",
        "            }",
        "            j -= 1",
        "        }",
        "    }",
        "    return out",
        "}",
        "",
    ],
    "rs_quote": [
        "fn rs_quote(s: string) -> string {",
        "    let mut out = \"\\\"\"",
        "    let mut i = 0",
        "    while i < len(s) {",
        "        let b = byte_at(s, i)",
        "        if b == 34 { out += \"\\\\\\\"\" }",
        "        else if b == 92 { out += \"\\\\\\\\\" }",
        "        else if b == 10 { out += \"\\\\n\" }",
        "        else if b == 13 { out += \"\\\\r\" }",
        "        else if b == 9 { out += \"\\\\t\" }",
        "        else if b < 32 || b == 127 {",
        "            out += \"\\\\u{\" + rs_hex(b) + \"}\"",
        "        } else {",
        "            out += slice(s, i, i + 1)",
        "        }",
        "        i += 1",
        "    }",
        "    return out + \"\\\"\"",
        "}",
        "",
        "fn rs_hex(n: int) -> string {",
        "    if n == 0 { return \"0\" }",
        "    let hexd = \"0123456789abcdef\"",
        "    let mut out = \"\"",
        "    let mut v = n",
        "    while v > 0 {",
        "        out = slice(hexd, v % 16, v % 16 + 1) + out",
        "        v = v / 16",
        "    }",
        "    return out",
        "}",
        "",
    ],
    "rs_pad": [
        "fn rs_pad(s: string, width: int, align: int, fill: string) -> string {",
        "    // align 0 left, 1 right, 2 center; width in chars",
        "    let mut chars = 0",
        "    let mut i = 0",
        "    while i < len(s) {",
        "        let b = byte_at(s, i)",
        "        if b < 128 || b >= 192 { chars += 1 }",
        "        i += 1",
        "    }",
        "    if chars >= width { return s }",
        "    let padn = width - chars",
        "    if align == 0 { return s + repeat(fill, padn) }",
        "    if align == 1 { return repeat(fill, padn) + s }",
        "    let left = padn / 2",
        "    return repeat(fill, left) + s + repeat(fill, padn - left)",
        "}",
        "",
        "fn rs_zero_pad(s: string, width: int) -> string {",
        "    let mut chars = 0",
        "    let mut i = 0",
        "    while i < len(s) {",
        "        let b = byte_at(s, i)",
        "        if b < 128 || b >= 192 { chars += 1 }",
        "        i += 1",
        "    }",
        "    if chars >= width { return s }",
        "    let padn = width - chars",
        "    if starts_with(s, \"-\") || starts_with(s, \"+\") {",
        "        return slice(s, 0, 1) + repeat(\"0\", padn) + slice(s, 1, len(s))",
        "    }",
        "    return repeat(\"0\", padn) + s",
        "}",
        "",
        "fn rs_plus(s: string) -> string {",
        "    if starts_with(s, \"-\") || s == \"NaN\" { return s }",
        "    return \"+\" + s",
        "}",
        "",
        "fn rs_trunc_chars(s: string, n: int) -> string {",
        "    let mut chars = 0",
        "    let mut i = 0",
        "    while i < len(s) {",
        "        let b = byte_at(s, i)",
        "        if b < 128 || b >= 192 {",
        "            if chars == n { return slice(s, 0, i) }",
        "            chars += 1",
        "        }",
        "        i += 1",
        "    }",
        "    return s",
        "}",
        "",
    ],
    "rs_abs": [
        "fn rs_abs(x: int) -> int {",
        "    if x < 0 { return 0 - x }",
        "    return x",
        "}",
        "",
    ],
    "rs_pow": [
        "fn rs_pow(base: int, exp: int) -> int {",
        "    if exp < 0 {",
        "        eprint(\"pow exponent out of range\")",
        "        exit(101)",
        "    }",
        "    let mut out = 1",
        "    let mut i = 0",
        "    while i < exp {",
        "        out = out * base",
        "        i += 1",
        "    }",
        "    return out",
        "}",
        "",
    ],
    "rs_div": [
        "fn rs_div(a: int, b: int) -> int {",
        "    if b == 0 {",
        "        eprint(\"attempt to divide by zero\")",
        "        exit(101)",
        "    }",
        "    if a == 0 - 9223372036854775807 - 1 && b == 0 - 1 {",
        "        eprint(\"attempt to divide with overflow\")",
        "        exit(101)",
        "    }",
        "    return a / b",
        "}",
        "",
    ],
    "rs_rem": [
        "fn rs_rem(a: int, b: int) -> int {",
        "    if b == 0 {",
        "        eprint(\"attempt to calculate the remainder with \" + \"a divisor of zero\")",
        "        exit(101)",
        "    }",
        "    if a == 0 - 9223372036854775807 - 1 && b == 0 - 1 {",
        "        eprint(\"attempt to calculate the remainder with \" + \"overflow\")",
        "        exit(101)",
        "    }",
        "    return a % b",
        "}",
        "",
    ],
    "rs_shl": [
        "fn rs_shl(a: int, n: int) -> int {",
        "    return a << (n & 63)",
        "}",
        "",
        "fn rs_shr(a: int, n: int) -> int {",
        "    return a >> (n & 63)",
        "}",
        "",
    ],
    # Negative i64 -> usize would wrap to a huge value Ache
    # int cannot hold; trap like an index panic instead of
    # silently printing the negative number.
    "rs_usize": [
        "fn rs_usize(x: int) -> int {",
        "    if x < 0 {",
        "        eprint(\"usize cast of a negative value\")",
        "        exit(101)",
        "    }",
        "    return x",
        "}",
        "",
    ],
    # Saturating float -> i64, exact (Rust `as` semantics).
    "rs_f64_to_i64": [
        "fn rs_f64_to_i64(x: float) -> int {",
        "    if is_nan(x) { return 0 }",
        "    if x >= 9223372036854775808.0 {",
        "        return 9223372036854775807",
        "    }",
        "    if x <= 0.0 - 9223372036854775808.0 {",
        "        return 0 - 9223372036854775807 - 1",
        "    }",
        "    let mut v = x",
        "    let mut neg = false",
        "    if v < 0.0 {",
        "        neg = true",
        "        v = 0.0 - v",
        "    }",
        "    v = floor(v)",
        "    let mut out = 0",
        "    let mut bit = 4611686018427387904.0",
        "    let mut place = 4611686018427387904",
        "    while bit >= 1.0 {",
        "        if v >= bit {",
        "            v = v - bit",
        "            out = out + place",
        "        }",
        "        bit = bit / 2.0",
        "        place = place / 2",
        "    }",
        "    if neg { return 0 - out }",
        "    return out",
        "}",
        "",
    ],
    "rs_slice": [
        "fn rs_slice(s: string, lo: int, hi: int) -> string {",
        "    if lo < 0 || hi < lo || hi > len(s) {",
        "        eprint(\"byte index out of bounds\")",
        "        exit(101)",
        "    }",
        "    if lo < len(s) {",
        "        let b = byte_at(s, lo)",
        "        if b >= 128 && b < 192 {",
        "            eprint(\"byte index is not a char boundary\")",
        "            exit(101)",
        "        }",
        "    }",
        "    if hi < len(s) {",
        "        let b = byte_at(s, hi)",
        "        if b >= 128 && b < 192 {",
        "            eprint(\"byte index is not a char boundary\")",
        "            exit(101)",
        "        }",
        "    }",
        "    return slice(s, lo, hi)",
        "}",
        "",
    ],
    "rs_strcmp": [
        "fn rs_strcmp(a: string, b: string) -> int {",
        "    let mut i = 0",
        "    while i < len(a) && i < len(b) {",
        "        if byte_at(a, i) != byte_at(b, i) {",
        "            return byte_at(a, i) - byte_at(b, i)",
        "        }",
        "        i += 1",
        "    }",
        "    return len(a) - len(b)",
        "}",
        "",
    ],
    "rs_replace_n": [
        "fn rs_replace_n(s: string, old: string, new: string,",
        "                n: int) -> string {",
        "    // n < 0 means replace all",
        "    if old == \"\" {",
        "        // Rust inserts at each char boundary, ends too",
        "        let mut out = \"\"",
        "        let mut done = 0",
        "        let mut i = 0",
        "        while i < len(s) {",
        "            let b = byte_at(s, i)",
        "            if b < 128 || b >= 192 {",
        "                if n < 0 || done < n {",
        "                    out += new",
        "                    done += 1",
        "                }",
        "            }",
        "            out += slice(s, i, i + 1)",
        "            i += 1",
        "        }",
        "        if n < 0 || done < n { out += new }",
        "        return out",
        "    }",
        "    let mut out = \"\"",
        "    let mut rest = s",
        "    let mut done = 0",
        "    while n < 0 || done < n {",
        "        let at = index_of(rest, old)",
        "        if at < 0 { return out + rest }",
        "        out = out + slice(rest, 0, at) + new",
        "        rest = slice(rest, at + len(old), len(rest))",
        "        done += 1",
        "    }",
        "    return out + rest",
        "}",
        "",
    ],
    # UTF-8 decode: returns codepoint * 8 + byte length.
    "rs_utf8": [
        "fn rs_decode(s: string, i: int) -> int {",
        "    let b = byte_at(s, i)",
        "    if b < 128 { return b * 8 + 1 }",
        "    if b < 224 {",
        "        return ((b & 31) * 64 + (byte_at(s, i + 1) & 63)) * 8 + 2",
        "    }",
        "    if b < 240 {",
        "        return ((b & 15) * 4096 + (byte_at(s, i + 1) & 63) * 64 + (byte_at(s, i + 2) & 63)) * 8 + 3",
        "    }",
        "    return ((b & 7) * 262144 + (byte_at(s, i + 1) & 63) * 4096 + (byte_at(s, i + 2) & 63) * 64 + (byte_at(s, i + 3) & 63)) * 8 + 4",
        "}",
        "",
        "fn rs_is_ws(cp: int) -> bool {",
        "    // Rust char::is_whitespace (White_Space property)",
        "    if cp >= 9 && cp <= 13 { return true }",
        "    if cp == 32 || cp == 133 || cp == 160 { return true }",
        "    if cp == 5760 { return true }",
        "    if cp >= 8192 && cp <= 8202 { return true }",
        "    if cp == 8232 || cp == 8233 || cp == 8239 { return true }",
        "    if cp == 8287 || cp == 12288 { return true }",
        "    return false",
        "}",
        "",
        "fn rs_encode(cp: int) -> string {",
        "    if cp < 128 { return chr(cp) }",
        "    if cp < 2048 {",
        "        return chr(192 + cp / 64) + chr(128 + cp % 64)",
        "    }",
        "    if cp < 65536 {",
        "        return chr(224 + cp / 4096) + chr(128 + (cp / 64) % 64) + chr(128 + cp % 64)",
        "    }",
        "    return chr(240 + cp / 262144) + chr(128 + (cp / 4096) % 64) + chr(128 + (cp / 64) % 64) + chr(128 + cp % 64)",
        "}",
        "",
    ],
    "rs_trim": [
        "fn rs_trim(s: string, mode: int) -> string {",
        "    // mode 0 both, 1 start, 2 end",
        "    let mut lo = 0",
        "    let mut hi = len(s)",
        "    if mode != 2 {",
        "        while lo < hi {",
        "            let d = rs_decode(s, lo)",
        "            if !rs_is_ws(d / 8) { break }",
        "            lo += d % 8",
        "        }",
        "    }",
        "    if mode != 1 {",
        "        while hi > lo {",
        "            let mut j = hi - 1",
        "            while j > lo {",
        "                let b = byte_at(s, j)",
        "                if b < 128 || b >= 192 { break }",
        "                j -= 1",
        "            }",
        "            let d = rs_decode(s, j)",
        "            if !rs_is_ws(d / 8) { break }",
        "            hi = j",
        "        }",
        "    }",
        "    return slice(s, lo, hi)",
        "}",
        "",
    ],
    "rs_case": [
        "fn rs_case(s: string, up: bool) -> string {",
        "    let mut out = \"\"",
        "    let mut i = 0",
        "    let mut prev_letter = false",
        "    while i < len(s) {",
        "        let d = rs_decode(s, i)",
        "        let cp = d / 8",
        "        let n = d % 8",
        "        let mut mapped = cp",
        "        let mut extra = \"\"",
        "        let mut sigma_final = false",
        "        if cp == 931 && prev_letter {",
        "            sigma_final = true",
        "            let mut j = i + n",
        "            while j < len(s) && (byte_at(s, j) == 39 || byte_at(s, j) == 46 || byte_at(s, j) == 58) { j += 1 }",
        "            if j < len(s) {",
        "                let ncp = rs_decode(s, j) / 8",
        "                if (ncp >= 65 && ncp <= 90) || (ncp >= 97 && ncp <= 122) || (ncp >= 192 && ncp <= 687) || (ncp >= 880 && ncp <= 1023) || (ncp >= 1024 && ncp <= 1279) { sigma_final = false }",
        "            }",
        "        }",
        "        if up {",
        "            if cp >= 97 && cp <= 122 { mapped = cp - 32 }",
        "            else if cp >= 224 && cp <= 254 && cp != 247 { mapped = cp - 32 }",
        "            else if cp == 255 { mapped = 376 }",
        "            else if cp == 223 { mapped = 83; extra = \"S\" }",
        "            else if cp == 305 { mapped = 73 }",
        "            else if cp == 383 { mapped = 83 }",
        "            else if cp == 181 { mapped = 924 }",
        "            else if cp >= 945 && cp <= 961 && cp != 962 { mapped = cp - 32 }",
        "            else if cp == 962 { mapped = 931 }",
        "            else if cp >= 963 && cp <= 971 { mapped = cp - 32 }",
        "            else if cp >= 1072 && cp <= 1103 { mapped = cp - 32 }",
        "            else if cp >= 1104 && cp <= 1119 { mapped = cp - 80 }",
        "            else if cp >= 256 && cp <= 311 && cp % 2 == 1 { mapped = cp - 1 }",
        "            else if cp >= 313 && cp <= 328 && cp % 2 == 0 { mapped = cp - 1 }",
        "            else if cp >= 330 && cp <= 375 && cp % 2 == 1 { mapped = cp - 1 }",
        "        } else {",
        "            if cp >= 65 && cp <= 90 { mapped = cp + 32 }",
        "            else if cp >= 192 && cp <= 222 && cp != 215 { mapped = cp + 32 }",
        "            else if cp == 376 { mapped = 255 }",
        "            else if cp == 304 { mapped = 105; extra = rs_encode(775) }",
        "            else if cp == 8490 { mapped = 107 }",
        "            else if cp == 8491 { mapped = 229 }",
        "            else if cp >= 913 && cp <= 929 { mapped = cp + 32 }",
        "            else if cp == 931 { if sigma_final { mapped = 962 } else { mapped = 963 } }",
        "            else if cp >= 932 && cp <= 937 { mapped = cp + 32 }",
        "            else if cp >= 1040 && cp <= 1071 { mapped = cp + 32 }",
        "            else if cp >= 1024 && cp <= 1039 { mapped = cp + 80 }",
        "            else if cp >= 256 && cp <= 311 && cp % 2 == 0 { mapped = cp + 1 }",
        "            else if cp >= 313 && cp <= 328 && cp % 2 == 1 { mapped = cp + 1 }",
        "            else if cp >= 330 && cp <= 375 && cp % 2 == 0 { mapped = cp + 1 }",
        "        }",
        "        if mapped == cp && extra == \"\" && cp >= 128 {",
        "            // Unmapped non-ASCII: pass through only in",
        "            // ranges with no case mapping at all",
        "            // (punctuation, uncased scripts, CJK, kana,",
        "            // Hangul, symbols/emoji). Anything else",
        "            // might map in Rust, so trap instead of",
        "            // silently returning it unchanged.",
        "            let safe = (cp >= 160 && cp <= 191) || cp == 215 || cp == 247 || (cp >= 1424 && cp <= 4255) || (cp >= 4352 && cp <= 5023) || (cp >= 8192 && cp <= 8303) || (cp >= 9728 && cp <= 10239) || (cp >= 12288 && cp <= 12543) || (cp >= 13312 && cp <= 40959) || (cp >= 44032 && cp <= 55203) || (cp >= 63744 && cp <= 64255) || (cp >= 126976 && cp <= 129791) || (cp >= 131072 && cp <= 195103)",
        "            if !safe {",
        "                eprint(\"unicode case mapping not converted\")",
        "                exit(101)",
        "            }",
        "        }",
        "        out += rs_encode(mapped) + extra",
        "        if cp != 39 && cp != 46 && cp != 58 { prev_letter = (cp >= 65 && cp <= 90) || (cp >= 97 && cp <= 122) || (cp >= 192 && cp <= 687) || (cp >= 880 && cp <= 1023) || (cp >= 1024 && cp <= 1279) }",
        "        i += n",
        "    }",
        "    return out",
        "}",
        "",
    ],
    "rs_range_last": [
        "fn rs_range_last(lo: int, end: int, step: int) -> int {",
        "    // last term of lo, lo+step, ... <= end (lo <= end,",
        "    // step > 0); unsigned long division on the wrapped",
        "    // difference so lo=i64::MIN, end=i64::MAX works",
        "    let diff = end - lo",
        "    let mut quot = 0",
        "    let mut rem = 0",
        "    let mut i = 63",
        "    while i >= 0 {",
        "        rem = (rem << 1) | ((diff >> i) & 1)",
        "        if (rem ^ (0 - 9223372036854775807 - 1)) >= (step ^ (0 - 9223372036854775807 - 1)) {",
        "            rem = rem - step",
        "            quot = quot | (1 << i)",
        "        }",
        "        i -= 1",
        "    }",
        "    return lo + quot * step",
        "}",
        "",
    ],
}


class Converter:
    def __init__(self, source, name="library"):
        self.source = source
        self.name = name
        self.diags = []
        self.helpers = set()
        self.structs = {}    # name -> [(field, type)] type strings
        self.struct_kind = {}
        self.enums = {}      # name -> [(variant, payloadtype|None)]
        self.funcs = {}      # name -> (params, ret) params [(n,t)]
        self.methods = {}    # (type, name) -> dict
        self.consts = {}     # name -> type
        self.aliases = {}
        self.has_main = False
        self.tmp = 0
        self.hoist = []      # lines to emit before current stmt
        self.indent = 1
        self.cur_ret = "unit"
        self.cur_self = None  # (type, kind) inside method
        self.loop_value = []  # stack of dest var or None
        self.arm_helpers = []
        self.wrappers = {}   # (type, method) -> wrapper struct name
        self.derive_eq = set()
        self.source_idents = set()
        self.fresh_prefix = "rs_t"
        self.cur_wrapper = None
        self.allow_keys_collect = 0
        self.usize_arith_ok = set()

    def diag(self, line, code, message):
        self.diags.append(Diag(line, code, message))
        raise Refuse()

    def fresh(self, prefix=None):
        self.tmp += 1
        return "%s%d" % (prefix or self.fresh_prefix, self.tmp)

    def helper(self, h):
        self.helpers.add(h)
        if h == "rs_fixed":
            self.helpers.add("rs_f64_to_i64")
        if h in ("rs_trim", "rs_case"):
            self.helpers.add("rs_utf8")

    # ---------- evaluation-order utilities ----------
    def is_simple(self, code):
        """Snapshot-stable code: evaluating it later, after
        hoisted lines have run, yields the same value.
        Only literals qualify. A plain name or field/index
        read is NOT stable: a later hoisted mutation of
        that place (c.v captured before c.inc() hoists)
        would be re-read with the new value, while Rust
        evaluated the operand before the mutation."""
        if not code:
            return True
        if re.fullmatch(r"-?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?",
                        code):
            return True
        if code in ("true", "false"):
            return True
        if re.fullmatch(r'"([^"\\]|\\.)*"', code):
            return True
        return False

    def is_place_like(self, code):
        """Code naming a place, usable as a writeback
        target: a name, field chain, or index chain."""
        return bool(code) and bool(re.fullmatch(
            r"[A-Za-z_][A-Za-z0-9_]*"
            r"(\.[A-Za-z_][A-Za-z0-9_]*"
            r"|\[[A-Za-z_][A-Za-z0-9_]*\])*", code))

    # ---------- usize / fixed-array provenance ----------
    # Env entries are (type, ache_name, tag); tag is
    # "usize" for a usize value, "vec[usize]" for a Vec
    # of usize, "array"/"array[usize]" for a fixed array
    # [T; N] (which resolves to the same vec[...] Ache
    # type as Vec but is Copy in Rust, where Vec moves),
    # "ref-array"/"ref-array[usize]" for a reference to
    # one (binding it aliases, as a reference should;
    # dereferencing it copies), else "". Ache int is
    # signed, so usize
    # arithmetic (which wraps unsigned / underflows) is
    # refused wherever the value came from: len(), a
    # cast, an annotation, or a copy/alias of any of
    # those. Tracking the tag in env scopes it with the
    # binding, so shadowing and other functions are not
    # confused by a same-named variable.
    def _type_tag(self, ty):
        """Tag from a type annotation node."""
        if ty is None:
            return ""
        if ty[0] == "named" and ty[1] == ["usize"]:
            return "usize"
        if ty[0] == "named" and ty[1][-1] == "Vec" \
                and len(ty[2]) == 1 \
                and ty[2][0][0] == "named" \
                and ty[2][0][1] == ["usize"]:
            return "vec[usize]"
        if ty[0] == "array":
            if ty[1][0] == "named" \
                    and ty[1][1] == ["usize"]:
                return "array[usize]"
            return "array"
        return ""

    def _shallow_type(self, e, env):
        """Best-effort type without emitting, or None."""
        kind = e["kind"]
        if kind == "path" and len(e["parts"]) == 1:
            ent = env.get(e["parts"][0])
            return ent[0] if ent else None
        if kind == "field":
            ty = self._shallow_type(e["obj"], env)
            if ty in self.structs:
                return dict(self.structs[ty]).get(e["name"])
            return None
        if kind == "index":
            ty = self._shallow_type(e["obj"], env)
            if ty and ty.startswith("vec["):
                return ty[4:-1]
            return "int" if ty == "map[string]int" else None
        if kind == "call" and e["fn"]["kind"] == "path":
            parts = e["fn"]["parts"]
            if len(parts) == 1 and parts[0] in self.funcs:
                return self.funcs[parts[0]][1]
            if len(parts) == 1 and parts[0] in self.structs:
                return parts[0]
            if len(parts) == 2:
                m = self.methods.get((parts[0], parts[1]))
                if m is not None:
                    return parts[0] if m["ret"] in (
                        "&self", "&mutself") else m["ret"]
            return None
        if kind == "method":
            ty = self._shallow_type(e["obj"], env)
            if ty in self.structs or ty in self.enums:
                m = self.methods.get((ty, e["name"]))
                if m is not None:
                    return ty if m["ret"] in (
                        "&self", "&mutself") else m["ret"]
                return ty if e["name"] == "clone" else None
            if e["name"] == "len":
                return "int"
            if e["name"] == "clone":
                return ty
            return None
        if kind == "structlit":
            return e["parts"][-1]
        if kind in ("ref",):
            return self._shallow_type(e["expr"], env)
        if kind == "unary" and e["op"] == "*":
            return self._shallow_type(e["expr"], env)
        return None

    def _is_usize_expr(self, e, env):
        kind = e["kind"]
        if kind == "path" and len(e["parts"]) == 1:
            ent = env.get(e["parts"][0])
            return bool(ent) and len(ent) > 2 \
                and ent[2] == "usize"
        if kind == "num":
            return e["suffix"] == "usize"
        if kind == "cast":
            return e["ty"][0] == "named" \
                and e["ty"][1] == ["usize"]
        if kind == "ref":
            return self._is_usize_expr(e["expr"], env)
        if kind == "unary" and e["op"] == "*":
            return self._is_usize_expr(e["expr"], env)
        if kind == "index":
            return self._is_vec_usize_expr(e["obj"], env)
        if kind == "method":
            name = e["name"]
            if name == "len":
                # A user method named len returning i64 is
                # not usize; container/string len is.
                ty = self._shallow_type(e["obj"], env)
                if (ty in self.structs or ty in self.enums) \
                        and (ty, "len") in self.methods:
                    return False
                return True
            if name in ("clone", "min", "max"):
                return self._is_usize_expr(e["obj"], env)
            if name in ("unwrap", "unwrap_or", "expect"):
                inner = e["obj"]
                if inner["kind"] == "method" and inner["name"] \
                        in ("copied", "cloned"):
                    inner = inner["obj"]
                if inner["kind"] == "method" and inner["name"] \
                        in ("get", "first", "last", "pop"):
                    return self._is_vec_usize_expr(
                        inner["obj"], env)
                return False
            if name == "remove":
                return self._is_vec_usize_expr(e["obj"], env)
            return False
        if kind == "call" and e["fn"]["kind"] == "path":
            parts = e["fn"]["parts"]
            if parts[-1] in ("min", "max") and (
                    len(parts) == 1 or "cmp" in parts):
                return any(self._is_usize_expr(a, env)
                           for a in e["args"])
            return False
        if kind == "block":
            return e["tail"] is not None \
                and self._is_usize_expr(e["tail"], env)
        if kind in ("if", "iflet"):
            if self._is_usize_expr(e["then"], env):
                return True
            return e["els"] is not None \
                and self._is_usize_expr(e["els"], env)
        if kind == "match":
            return any(self._is_usize_expr(arm["body"], env)
                       for arm in e["arms"])
        if kind == "loop":
            found = []

            def walk(x):
                if isinstance(x, dict):
                    if x.get("kind") == "break" \
                            and x.get("expr") is not None:
                        found.append(x["expr"])
                    for v in x.values():
                        walk(v)
                elif isinstance(x, list):
                    for v in x:
                        walk(v)
            walk(e["body"])
            return any(self._is_usize_expr(x, env)
                       for x in found)
        return False

    def _is_vec_usize_expr(self, e, env):
        kind = e["kind"]
        if kind == "path" and len(e["parts"]) == 1:
            ent = env.get(e["parts"][0])
            return bool(ent) and len(ent) > 2 \
                and ent[2] in ("vec[usize]", "array[usize]",
                               "ref-array[usize]")
        if kind == "ref":
            return self._is_vec_usize_expr(e["expr"], env)
        if kind == "unary" and e["op"] == "*":
            return self._is_vec_usize_expr(e["expr"], env)
        if kind == "method" and e["name"] in (
                "clone", "iter", "into_iter"):
            return self._is_vec_usize_expr(e["obj"], env)
        if kind == "macro" and e["name"] == "vec":
            if e["repeat"] is not None:
                return self._is_usize_expr(e["repeat"][0], env)
            return any(self._is_usize_expr(el, env)
                       for el in (e["elems"] or []))
        if kind == "arraylit":
            return any(self._is_usize_expr(el, env)
                       for el in e["elems"])
        if kind == "arrayrepeat":
            return self._is_usize_expr(e["elem"], env)
        if kind == "block":
            return e["tail"] is not None \
                and self._is_vec_usize_expr(e["tail"], env)
        if kind in ("if", "iflet"):
            if self._is_vec_usize_expr(e["then"], env):
                return True
            return e["els"] is not None \
                and self._is_vec_usize_expr(e["els"], env)
        if kind == "match":
            return any(self._is_vec_usize_expr(arm["body"], env)
                       for arm in e["arms"])
        return False

    def _array_tag(self, e, env):
        """\"array\"/\"array[usize]\" if e's value is a fixed
        array [T; N], else \"\". A fixed array is Copy:
        binding or assigning it must copy the Ache array,
        or the two names alias one array and a write
        through either is visible through both (a Vec
        move aliases correctly, since the source is dead
        in valid Rust). Dereferencing a reference to an
        array (*r, *&a) is a copy too; binding the
        reference itself is not (see _ref_array_tag)."""
        kind = e["kind"]
        if kind in ("arraylit", "arrayrepeat"):
            if self._is_vec_usize_expr(e, env):
                return "array[usize]"
            return "array"
        if kind == "path" and len(e["parts"]) == 1:
            ent = env.get(e["parts"][0])
            if ent and len(ent) > 2 \
                    and ent[2].startswith("array"):
                return ent[2]
            return ""
        if kind == "unary" and e["op"] == "*":
            tag = self._ref_array_tag(e["expr"], env)
            if tag:
                return tag[len("ref-"):]
            # *&a: the reference is formed and dereferenced
            # in one expression, so no binding carries the
            # ref tag; look through the & directly.
            if e["expr"]["kind"] == "ref":
                return self._array_tag(e["expr"]["expr"], env)
            return ""
        if kind == "block":
            if e["tail"] is None:
                return ""
            benv = dict(env)
            for st in e["stmts"]:
                if st["kind"] == "let" and st["name"] != "_":
                    benv[st["name"]] = (
                        None, st["name"],
                        self._expr_tag(st["init"], benv,
                                       st["ty"]))
            return self._array_tag(e["tail"], benv)
        if kind in ("if", "iflet"):
            tag = self._array_tag(e["then"], env)
            if tag:
                return tag
            if e["els"] is not None:
                return self._array_tag(e["els"], env)
            return ""
        if kind == "match":
            for arm in e["arms"]:
                tag = self._array_tag(arm["body"], env)
                if tag:
                    return tag
            return ""
        if kind == "loop":
            found = []

            def walk(x):
                if isinstance(x, dict):
                    if x.get("kind") == "break" \
                            and x.get("expr") is not None:
                        found.append(x["expr"])
                    for v in x.values():
                        walk(v)
                elif isinstance(x, list):
                    for v in x:
                        walk(v)
            walk(e["body"])
            for x in found:
                tag = self._array_tag(x, env)
                if tag:
                    return tag
            return ""
        if kind == "method" and e["name"] == "clone":
            # a.clone(), (*r).clone() and r.clone() (autoderef)
            # all produce a fresh array value.
            tag = self._array_tag(e["obj"], env)
            if tag:
                return tag
            tag = self._ref_array_tag(e["obj"], env)
            if tag:
                return tag[len("ref-"):]
            return ""
        return ""

    def _ref_array_tag(self, e, env):
        """\"ref-array\"/\"ref-array[usize]\" if e's value is
        a reference to a fixed array, else \"\". Binding or
        copying the reference aliases the array, which is
        correct; only a dereference of it copies."""
        kind = e["kind"]
        if kind == "ref":
            tag = self._array_tag(e["expr"], env)
            if tag:
                return "ref-" + tag
            return ""
        if kind == "path" and len(e["parts"]) == 1:
            ent = env.get(e["parts"][0])
            if ent and len(ent) > 2 \
                    and ent[2].startswith("ref-array"):
                return ent[2]
            return ""
        if kind == "block":
            if e["tail"] is None:
                return ""
            benv = dict(env)
            for st in e["stmts"]:
                if st["kind"] == "let" and st["name"] != "_":
                    benv[st["name"]] = (
                        None, st["name"],
                        self._expr_tag(st["init"], benv,
                                       st["ty"]))
            return self._ref_array_tag(e["tail"], benv)
        if kind in ("if", "iflet"):
            tag = self._ref_array_tag(e["then"], env)
            if tag:
                return tag
            if e["els"] is not None:
                return self._ref_array_tag(e["els"], env)
            return ""
        if kind == "match":
            for arm in e["arms"]:
                tag = self._ref_array_tag(arm["body"], env)
                if tag:
                    return tag
            return ""
        return ""

    def _expr_tag(self, e, env, annotation=None):
        tag = self._type_tag(annotation)
        if tag:
            return tag
        tag = self._array_tag(e, env)
        if tag:
            return tag
        tag = self._ref_array_tag(e, env)
        if tag:
            return tag
        if self._is_usize_expr(e, env):
            return "usize"
        if self._is_vec_usize_expr(e, env):
            return "vec[usize]"
        return ""

    def _allow_usize_arith(self, e):
        """Mark usize arithmetic in e as allowed. Only for
        index/capacity positions, where the bounds or
        capacity guard traps on the signed result exactly
        when Rust would panic on the unsigned one
        (xs[xs.len() - 1] on an empty vec). Arithmetic
        nested inside a call argument is not marked: its
        result could escape as a value."""
        if e["kind"] in ("bin", "unary", "cast", "ref"):
            self.usize_arith_ok.add(id(e))
            for key in ("left", "right", "expr"):
                if key in e and isinstance(e[key], dict):
                    self._allow_usize_arith(e[key])

    def temp(self, code, mut=False):
        """Hoist `let tmp = code` now; return tmp. Caller must
        have already captured any hoist the code depends on
        into self.hoist (the normal emit flow)."""
        tmp = self.fresh()
        self.hoist_line(self.indent, "let %s%s = %s"
                        % ("mut " if mut else "", tmp, code))
        return tmp

    def temp_if_needed(self, code, mut=False):
        # mut=True asks for a place to write back through:
        # keep place-like code as the place itself. Other
        # callers ask for a snapshot value, which must be
        # temped unless it is a literal (see is_simple).
        if mut and self.is_place_like(code):
            return code
        if self.is_simple(code):
            return code
        return self.temp(code, mut=mut)

    def panic_guard(self, cond, message):
        self.panic_guard_code(cond, ache_str(message))

    def panic_guard_code(self, cond, message_code):
        self.hoist_line(self.indent, "if !(%s) {" % cond)
        self.hoist_line(self.indent + 1,
                        "eprint(%s)" % message_code)
        self.hoist_line(self.indent + 1, "exit(101)")
        self.hoist_line(self.indent, "}")

    def emit_seq(self, items, env):
        """Emit [(node, want)] left to right. Hoisted lines
        from a later item must not jump ahead of an effectful
        earlier item, so such an earlier item is temped
        before the later item's hoist. Returns [(code, ty)]."""
        outer = self.hoist
        segments = []
        for node_, want in items:
            self.hoist = []
            code, ty = self.emit_expr(node_, env, want=want)
            segments.append([self.hoist, code, ty])
        self.hoist = outer
        for i in range(1, len(segments)):
            if not segments[i][0]:
                continue
            for j in range(i):
                if segments[j][1] and \
                        not self.is_simple(segments[j][1]):
                    tmp = self.fresh()
                    segments[i][0] = [
                        "    " * self.indent
                        + "let %s = %s" % (tmp, segments[j][1])
                    ] + segments[i][0]
                    segments[j][1] = tmp
        for seg in segments:
            self.hoist += seg[0]
        return [(code, ty) for _, code, ty in segments]

    # ---------- type resolution ----------
    def resolve_type(self, ty, boundary=False, line=0):
        """Rust type tuple -> Ache type string:
        int/float/bool/string/unit/vec[int]/vec[string]/
        map[string]int/<StructName>/<EnumName>"""
        kind = ty[0]
        if kind == "unit":
            return "unit"
        if kind == "ref":
            inner, mut, ln = ty[1], ty[2], ty[3]
            if inner[0] == "named" and inner[1] == ["str"] \
                    and not mut:
                return "string"
            if inner[0] == "slice":
                if mut:
                    self.diag(ln, "container-boundary",
                              "&mut slice parameters are not "
                              "converted; use &[i64] read-only")
                if boundary != "param":
                    self.diag(ln, "container-boundary",
                              "slice types only convert as "
                              "read-only parameters")
                elem = self.resolve_type(inner[1], boundary=False)
                if elem not in ("int", "string"):
                    self.diag(ln, "unsupported-type",
                              "slices of %s are not converted"
                              % elem)
                return "slice[%s]" % elem
            self.diag(ln, "unsupported-type",
                      "reference types other than &str are not "
                      "converted; pass by value")
        if kind == "slice":
            self.diag(ty[2], "container-boundary",
                      "slice types are not converted; keep "
                      "containers inside one function")
        if kind == "array":
            elem = self.resolve_type(ty[1], boundary=False)
            if elem in ("int", "string"):
                if boundary:
                    self.diag(ty[2], "container-boundary",
                              "array parameters are not converted; "
                              "keep containers inside one function")
                return "vec[%s]" % elem
            self.diag(ty[2], "unsupported-type",
                      "arrays of %s are not converted; Ache "
                      "arrays hold int or string" % elem)
        if kind == "tuple":
            self.diag(ty[1], "unsupported-type",
                      "tuple types are not converted; declare a "
                      "struct")
        if kind == "dyn":
            self.diag(ty[1], "unsupported-type",
                      "dyn/impl trait types are not converted; "
                      "name a concrete type")
        # named
        parts, args, ln = ty[1], ty[2], ty[3]
        name = parts[-1]
        if name in self.aliases and not args:
            return self.aliases[name]
        if name == "Vec" and len(args) == 1:
            elem = self.resolve_type(args[0], boundary=False)
            if elem not in ("int", "string"):
                self.diag(ln, "unsupported-type",
                          "Vec of %s is not converted; Ache "
                          "arrays hold int or string" % elem)
            if boundary:
                self.diag(ln, "container-boundary",
                          "Vec parameters/returns are not "
                          "converted; keep containers inside one "
                          "function")
            return "vec[%s]" % elem
        if name == "HashMap" and len(args) == 2:
            k = self.resolve_type(args[0], boundary=False)
            v = self.resolve_type(args[1], boundary=False)
            if k != "string" or v != "int":
                self.diag(ln, "unsupported-type",
                          "only HashMap<String, i64> is converted")
            if boundary:
                self.diag(ln, "container-boundary",
                          "HashMap parameters/returns are not "
                          "converted; keep containers inside one "
                          "function")
            return "map[string]int"
        if name in ("Option", "Result"):
            self.diag(ln, "unsupported-type",
                      "Option/Result types are not converted; "
                      "handle the missing case explicitly")
        if name == "usize":
            if boundary:
                self.diag(ln, "unsupported-type",
                          "usize has no exact Ache equivalent "
                          "(Ache int is int64); use i64, usize is "
                          "only for lengths and indexes")
            return "int"
        if name in NARROW:
            self.diag(ln, "unsupported-type",
                      "%s has no exact Ache equivalent (Ache int "
                      "is int64, float is float64); use i64/f64"
                      % name)
        if name in SCALARS and not args:
            return SCALARS[name]
        if name in self.structs and not args:
            return name
        if name in self.enums and not args:
            return name
        if args:
            self.diag(ln, "unsupported",
                      "generics are not converted; write the "
                      "concrete i64/String version")
        if name in ("Box", "Rc", "Arc", "RefCell", "Cell", "Cow",
                    "BTreeMap", "HashSet", "VecDeque"):
            self.diag(ln, "unsupported-type",
                      "%s is not converted" % name)
        self.diag(ln, "unknown-type",
                  "unknown type %s" % "::".join(parts))

    def zero_code(self, ty, line):
        if ty == "int":
            return "0"
        if ty == "float":
            return "0.0"
        if ty == "bool":
            return "false"
        if ty == "string":
            return '""'
        if ty == "vec[int]":
            return "[]"
        if ty == "vec[string]":
            return 'split("", ",")'
        if ty == "map[string]int":
            return "map_new()"
        if ty in self.structs:
            fields = self.structs[ty]
            return "%s(%s)" % (ty, ", ".join(
                self.zero_code(ft, line) for _, ft in fields))
        if ty in self.enums:
            var, payload = self.enums[ty][0]
            if payload is None:
                return "%s.%s" % (ty, var)
            return "%s.%s(%s)" % (ty, var,
                                  self.zero_code(payload, line))
        self.diag(line, "unsupported-type",
                  "no default value for type %s" % ty)

    def ache_type_name(self, ty):
        if ty.startswith("slice["):
            return "[%s]" % ty[6:-1]
        return ty

    # ---------- top level ----------
    def run(self):
        toks = tokenize(self.source, self.diags)
        if self.diags:
            return self._fail()
        # Generated names must not collide with user names:
        # helpers and match-arm helpers are refused outright,
        # temporaries move to a prefix the source never uses.
        helper_names = set(HELPERS) | {"rs_hex", "rs_decode",
                                       "rs_is_ws", "rs_encode",
                                       "rs_zero_pad", "rs_plus",
                                       "rs_trunc_chars"}
        for t in toks:
            if t.kind != "id":
                continue
            self.source_idents.add(t.val)
            if t.val in helper_names or \
                    re.fullmatch(r"rs_arm[0-9]+", t.val):
                self.diags.append(Diag(
                    t.line, "reserved-name",
                    "name %s collides with a converter helper; "
                    "rename it" % (t.val,)))
        if self.diags:
            return self._fail()
        prefix = "rs_t"
        while any(n.startswith(prefix)
                  for n in self.source_idents):
            prefix += "t"
        self.fresh_prefix = prefix
        p = Parser(toks, self.diags)
        decls = []
        while p.peek().kind != "eof":
            try:
                decls += self.parse_item(p)
            except Refuse:
                # resync at next item keyword at brace depth 0
                depth = 0
                while p.peek().kind != "eof":
                    v = p.peek().val
                    if v == "{":
                        depth += 1
                    elif v == "}":
                        if depth == 0:
                            p.next()
                            continue
                        depth -= 1
                        p.next()
                        if depth == 0:
                            break
                        continue
                    if depth == 0 and v in (
                            "fn", "struct", "enum", "impl", "use",
                            "const", "pub", "#", "trait", "mod",
                            "type", "static"):
                        break
                    p.next()
                if len(self.diags) > 30:
                    break
        # Duplicate top-level names and mangled method names
        # colliding with a declaration would emit duplicate
        # Ache definitions; refuse instead.
        top_names = {}
        for d in decls:
            if d["kind"] in ("structdecl", "enumdecl",
                             "constdecl", "funcdecl"):
                if d["name"] in top_names:
                    self.diags.append(Diag(
                        d["line"], "reserved-name",
                        "duplicate top-level name %s"
                        % d["name"]))
                top_names[d["name"]] = d["line"]
        generated = {}
        for d in decls:
            if d["kind"] == "methoddecl":
                mangled = "%s_%s" % (d["impl_type"], d["name"])
                names = [mangled]
                if d.get("self_kind") == "mut" and d["ret"] \
                        not in ("unit", "&self", "&mutself"):
                    names.append(mangled + "_ret")
                for nm in names:
                    if nm in top_names or nm in generated:
                        self.diags.append(Diag(
                            d["line"], "reserved-name",
                            "method %s::%s mangles to %s, which "
                            "collides with another declaration; "
                            "rename one of them"
                            % (d["impl_type"], d["name"], nm)))
                    generated[nm] = d["line"]
        if self.diags:
            return self._fail()
        # emit: structs, enums, consts, wrappers, funcs, helpers
        lines = []
        for d in decls:
            if d["kind"] == "structdecl":
                lines += self.emit_struct(d)
            elif d["kind"] == "enumdecl":
                lines += self.emit_enum(d)
        for d in decls:
            if d["kind"] == "constdecl":
                try:
                    lines += self.emit_const(d)
                except Refuse:
                    pass
        fn_lines = []
        for d in decls:
            if d["kind"] in ("funcdecl", "methoddecl"):
                try:
                    fn_lines += self.emit_func(d)
                except Refuse:
                    pass
        for wname, fields in sorted(self.wrappers.values()):
            lines.append("struct %s {" % wname)
            for i, (fn_, ft) in enumerate(fields):
                comma = "," if i < len(fields) - 1 else ""
                lines.append("    %s: %s%s" % (fn_, ft, comma))
            lines.append("}")
            lines.append("")
        lines += self.arm_helpers
        lines += fn_lines
        if self.diags:
            return self._fail()
        if not self.has_main:
            lines += ["fn main() {", "}", ""]
        helper_lines = []
        for h in sorted(self.helpers):
            helper_lines += HELPERS[h]
        code = "\n".join(helper_lines + lines).rstrip() + "\n"
        return {"ok": True, "ache_code": code, "diagnostics": []}

    def _fail(self):
        seen = set()
        out = []
        for d in self.diags:
            key = (d.line, d.code, d.message)
            if key not in seen:
                seen.add(key)
                out.append(d.as_dict())
        out.sort(key=lambda d: d["line"])
        return {"ok": False, "ache_code": None, "diagnostics": out}

    def check_attrs(self, attrs, allow_derive=True):
        derives = set()
        for name, inner, line in attrs:
            if name in ("allow", "warn", "doc",
                        "!allow", "!warn", "!doc"):
                continue
            if name == "derive" and allow_derive:
                for d in inner:
                    if d in ("Clone", "Copy", "PartialEq", "Eq",
                             "Debug", "Default", "Hash",
                             "PartialOrd", "Ord"):
                        derives.add(d)
                    else:
                        self.diag(line, "unsupported",
                                  "derive(%s) is not converted" % d)
                continue
            self.diag(line, "unsupported",
                      "attribute #[%s] is not converted" % name)
        return derives

    def parse_item(self, p):
        attrs = []
        if p.at("#"):
            attrs = p.parse_attrs()
        p.accept("pub")
        if p.at("("):  # pub(crate) already consumed pub
            depth = 0
            while True:
                tk = p.next()
                if tk.val == "(":
                    depth += 1
                elif tk.val == ")":
                    depth -= 1
                    if depth == 0:
                        break
                if tk.kind == "eof":
                    break
        t = p.peek()
        if t.kind == "eof" and attrs:
            self.check_attrs(attrs, allow_derive=False)
            return []
        if t.val == "use":
            self.check_attrs(attrs, allow_derive=False)
            return self.parse_use(p)
        if t.val == "fn":
            self.check_attrs(attrs, allow_derive=False)
            return [self.parse_fn(p, None)]
        if t.val == "struct":
            derives = self.check_attrs(attrs)
            return [self.parse_struct(p, derives)]
        if t.val == "enum":
            derives = self.check_attrs(attrs)
            return [self.parse_enum(p, derives)]
        if t.val == "impl":
            self.check_attrs(attrs, allow_derive=False)
            return self.parse_impl(p)
        if t.val == "const":
            self.check_attrs(attrs, allow_derive=False)
            return [self.parse_const(p)]
        if t.val == "type":
            self.check_attrs(attrs, allow_derive=False)
            return self.parse_alias(p)
        if t.val == "trait":
            self.diag(t.line, "unsupported-type",
                      "traits are not converted; use inherent "
                      "impl methods")
        if t.val == "mod":
            self.diag(t.line, "unsupported",
                      "modules are not converted; put everything "
                      "in one file")
        if t.val == "static":
            self.diag(t.line, "unsupported",
                      "static items are not converted; use const")
        if t.val in ("async", "unsafe", "extern"):
            self.diag(t.line, "unsupported",
                      "%s code is not converted" % (t.val,))
        if t.val == ";":
            p.next()
            return []
        self.diag(t.line, "unsupported",
                  "top-level %r is not converted" % (t.val,))

    def parse_use(self, p):
        t = p.expect("use")
        parts = []
        # collect until ;
        toks = []
        while not p.at(";") and p.peek().kind != "eof":
            toks.append(p.next())
        p.expect(";")
        path = "".join(x.val for x in toks)
        if path in ("std::collections::HashMap",
                    "std::collections::{HashMap}"):
            return []
        if path in ("std::cmp::{min,max}", "std::cmp::min",
                    "std::cmp::max"):
            return []
        self.diag(t.line, "unsupported-import",
                  "use %r is not converted; supported: "
                  "std::collections::HashMap" % path)

    def parse_alias(self, p):
        t = p.expect("type")
        name = p.expect_id().val
        if p.at("<"):
            self.diag(t.line, "unsupported",
                      "generics are not converted")
        p.expect("=")
        ty = self.parse_type_from(p)
        p.expect(";")
        resolved = self.resolve_type(ty, boundary=True)
        if resolved in ("int", "float", "bool", "string"):
            self.aliases[name] = resolved
            return []
        self.diag(t.line, "unsupported-type",
                  "type alias %s is not converted; use the "
                  "underlying type" % name)

    def parse_type_from(self, p):
        return p.parse_type()

    def parse_const(self, p):
        t = p.expect("const")
        name = p.expect_id().val
        p.expect(":")
        ty = p.parse_type()
        p.expect("=")
        init = p.parse_expr()
        p.expect(";")
        resolved = self.resolve_type(ty, boundary=True)
        if resolved not in ("int", "float", "bool", "string"):
            self.diag(t.line, "unsupported",
                      "const %s is not converted; only scalar "
                      "constants convert" % name)
        self.consts[name] = resolved
        return node("constdecl", t.line, name=name, ty=resolved,
                    init=init)

    def parse_struct(self, p, derives):
        t = p.expect("struct")
        name = p.expect_id().val
        if name in RESERVED:
            self.diag(t.line, "reserved-name",
                      "struct name %s collides with an Ache "
                      "builtin" % name)
        if p.at("<"):
            self.diag(t.line, "unsupported",
                      "generics are not converted; write the "
                      "concrete version")
        fields = []
        kind = "named"
        if p.accept(";"):
            kind = "unit"
        elif p.at("("):
            kind = "tuple"
            p.next()
            idx = 0
            while not p.at(")"):
                p.accept("pub")
                fty = p.parse_type()
                resolved = self.resolve_type(fty, boundary=True)
                fields.append(("f%d" % idx, resolved))
                idx += 1
                if not p.accept(","):
                    break
            p.expect(")")
            p.expect(";")
        else:
            p.expect("{")
            while not p.at("}"):
                if p.at("#"):
                    self.check_attrs(p.parse_attrs(),
                                     allow_derive=False)
                p.accept("pub")
                if p.at("("):
                    depth = 0
                    while True:
                        tk = p.next()
                        if tk.val == "(":
                            depth += 1
                        elif tk.val == ")":
                            depth -= 1
                            if depth == 0:
                                break
                fname = p.expect_id().val
                p.expect(":")
                fty = p.parse_type()
                resolved = self.resolve_type(fty, boundary=True)
                fields.append((fname, resolved))
                if not p.accept(","):
                    break
            p.expect("}")
        self.structs[name] = fields
        self.struct_kind[name] = kind
        if "PartialEq" in derives or "Eq" in derives:
            self.derive_eq.add(name)
        return node("structdecl", t.line, name=name, fields=fields)

    def parse_enum(self, p, derives):
        t = p.expect("enum")
        name = p.expect_id().val
        if name in RESERVED:
            self.diag(t.line, "reserved-name",
                      "enum name %s collides with an Ache builtin"
                      % name)
        if p.at("<"):
            self.diag(t.line, "unsupported",
                      "generics are not converted; write the "
                      "concrete version")
        p.expect("{")
        variants = []
        while not p.at("}"):
            if p.at("#"):
                self.check_attrs(p.parse_attrs(),
                                 allow_derive=False)
            vname = p.expect_id().val
            payload = None
            if p.at("("):
                p.next()
                pty = p.parse_type()
                if p.at(","):
                    self.diag(t.line, "unsupported",
                              "enum variants with multiple "
                              "payloads are not converted; use a "
                              "struct payload type with one field "
                              "per variant")
                p.expect(")")
                payload = self.resolve_type(pty, boundary=True)
                if payload not in ("int", "float", "bool",
                                   "string"):
                    self.diag(t.line, "unsupported-type",
                              "enum payload %s is not converted; "
                              "payloads must be i64, f64, bool or "
                              "String" % payload)
            elif p.at("{"):
                self.diag(t.line, "unsupported",
                          "struct variants are not converted; use "
                          "a tuple variant")
            if p.at("="):
                self.diag(t.line, "unsupported",
                          "enum discriminants are not converted")
            variants.append((vname, payload))
            if not p.accept(","):
                break
        p.expect("}")
        if not variants:
            self.diag(t.line, "unsupported",
                      "empty enums are not converted")
        self.enums[name] = variants
        if "PartialEq" in derives or "Eq" in derives:
            self.derive_eq.add(name)
        return node("enumdecl", t.line, name=name,
                    variants=variants)

    def parse_impl(self, p):
        t = p.expect("impl")
        if p.at("<"):
            self.diag(t.line, "unsupported",
                      "generics are not converted; write the "
                      "concrete version")
        # impl Type { } or impl Trait for Type { }
        first = p.expect_id()
        if p.at("for"):
            self.diag(t.line, "unsupported",
                      "trait impls are not converted; use "
                      "inherent impl methods")
        type_name = first.val
        if p.at("<"):
            self.diag(t.line, "unsupported",
                      "generics are not converted")
        if p.at("where"):
            self.diag(t.line, "unsupported",
                      "where clauses are not converted")
        p.expect("{")
        decls = []
        while not p.at("}"):
            attrs = []
            if p.at("#"):
                attrs = p.parse_attrs()
            p.accept("pub")
            if p.at("("):
                depth = 0
                while True:
                    tk = p.next()
                    if tk.val == "(":
                        depth += 1
                    elif tk.val == ")":
                        depth -= 1
                        if depth == 0:
                            break
            if p.at("const"):
                self.check_attrs(attrs, allow_derive=False)
                d = self.parse_const(p)
                d["name"] = "%s_%s" % (type_name, d["name"])
                self.consts[d["name"]] = d["ty"]
                decls.append(d)
                continue
            if p.at("type"):
                self.diag(p.peek().line, "unsupported",
                          "associated types are not converted")
            if p.at("fn"):
                self.check_attrs(attrs, allow_derive=False)
                decls.append(self.parse_fn(p, type_name))
                continue
            self.diag(p.peek().line, "unsupported",
                      "impl item %r is not converted"
                      % (p.peek().val,))
        p.expect("}")
        return decls

    def parse_fn(self, p, impl_type):
        t = p.expect("fn")
        name = p.expect_id().val
        if p.at("<"):
            self.diag(t.line, "unsupported",
                      "generics are not converted; write the "
                      "concrete i64/String version")
        p.expect("(")
        params = []   # (name, type, is_self_kind or None)
        while not p.at(")"):
            if p.at("self") or (p.at("&") and p.peek(1).val
                                in ("self", "mut")) \
                    or (p.at("mut") and p.peek(1).val == "self"):
                kind = "owned"
                if p.accept("&"):
                    if p.accept("mut"):
                        kind = "mut"
                    else:
                        kind = "ref"
                    p.expect("self")
                elif p.accept("mut"):
                    p.expect("self")
                    kind = "owned_mut"
                else:
                    p.expect("self")
                if impl_type is None:
                    self.diag(t.line, "unsupported",
                              "self parameter outside impl")
                params.append(("self", impl_type, kind))
            else:
                p.accept("mut")
                pname = p.expect_id().val
                p.expect(":")
                pty = p.parse_type()
                resolved = self.resolve_type(pty, boundary="param")
                params.append((pname, resolved, None))
            if not p.accept(","):
                break
        p.expect(")")
        ret = "unit"
        ret_raw = None
        if p.accept("->"):
            ret_raw = p.parse_type()
            # &Self / &mut Self special
            if ret_raw[0] == "ref" and ret_raw[1][0] == "named" \
                    and ret_raw[1][1] == ["Self"] and impl_type:
                ret = "&self" if not ret_raw[2] else "&mutself"
            elif ret_raw[0] == "named" \
                    and ret_raw[1] == ["Self"] and impl_type:
                ret = impl_type
            elif ret_raw[0] == "tuple":
                self.diag(t.line, "multiple-returns",
                          "tuple return values are not converted; "
                          "return a struct instead")
            else:
                ret = self.resolve_type(ret_raw, boundary=True)
        if p.at("where"):
            self.diag(t.line, "unsupported",
                      "where clauses are not converted")
        if p.at(";"):
            self.diag(t.line, "unsupported",
                      "function declarations without a body are "
                      "not converted")
        body = p.parse_block()
        # Self type in params
        fixed = []
        for pname, pty, sk in params:
            if pty == "Self" and impl_type:
                pty = impl_type
            fixed.append((pname, pty, sk))
        params = fixed
        if impl_type:
            self_kind = None
            real_params = []
            for pname, pty, sk in params:
                if sk:
                    self_kind = sk
                else:
                    real_params.append((pname, pty))
            if (impl_type, name) in self.methods:
                self.diag(t.line, "unsupported",
                          "duplicate method %s::%s"
                          % (impl_type, name))
            self.methods[(impl_type, name)] = {
                "self_kind": self_kind, "params": real_params,
                "ret": ret, "line": t.line}
            return node("methoddecl", t.line, name=name,
                        impl_type=impl_type, params=params,
                        ret=ret, body=body, self_kind=self_kind)
        if name == "main":
            self.has_main = True
            if params:
                self.diag(t.line, "unsupported",
                          "fn main with parameters is not "
                          "converted")
            if ret != "unit":
                self.diag(t.line, "unsupported",
                          "fn main returning a value is not "
                          "converted")
        if name in RESERVED:
            self.diag(t.line, "reserved-name",
                      "function name %s collides with an Ache "
                      "builtin" % name)
        self.funcs[name] = ([(n, ty) for n, ty, _ in params], ret)
        return node("funcdecl", t.line, name=name, params=params,
                    ret=ret, body=body, self_kind=None)

    # ---------- emission: declarations ----------
    def emit_struct(self, d):
        lines = ["struct %s {" % d["name"]]
        for i, (fname, fty) in enumerate(d["fields"]):
            comma = "," if i < len(d["fields"]) - 1 else ""
            lines.append("    %s: %s%s" % (fname, fty, comma))
        lines.append("}")
        lines.append("")
        return lines

    def emit_enum(self, d):
        lines = ["enum %s {" % d["name"]]
        for i, (vname, payload) in enumerate(d["variants"]):
            comma = "," if i < len(d["variants"]) - 1 else ""
            if payload is None:
                lines.append("    %s%s" % (vname, comma))
            else:
                lines.append("    %s(%s)%s" % (vname, payload,
                                                comma))
        lines.append("}")
        lines.append("")
        return lines

    def emit_const(self, d):
        env = {}
        self.hoist = []
        self.indent = 0
        code, ty = self.emit_expr(d["init"], env)
        if self.hoist:
            self.diag(d["line"], "unsupported",
                      "const initializer is not a constant "
                      "expression")
        code = self.coerce(code, ty, d["ty"], d["line"])
        return ["let %s = %s" % (d["name"], code), ""]

    def ache_name(self, name):
        if name in RESERVED:
            cand = name + "_v"
            while cand in RESERVED or \
                    cand in self.source_idents:
                cand += "_v"
            return cand
        return name

    def emit_func(self, d):
        impl_type = d.get("impl_type")
        self_kind = d.get("self_kind")
        ret = d["ret"]
        is_mut_method = self_kind == "mut"
        out_name = d["name"]
        if impl_type:
            out_name = "%s_%s" % (impl_type, d["name"])
        env = {}
        param_strs = []
        for pname, pty, sk in d["params"]:
            an = self.ache_name(pname)
            env[pname] = (pty, an, "")
            param_strs.append(
                "%s: %s" % (an, self.ache_type_name(pty)))
        # return type mapping
        ache_ret = ret
        wrapper = None
        if is_mut_method:
            if ret == "unit":
                ache_ret = impl_type
            elif ret in ("&self", "&mutself"):
                ache_ret = impl_type
            else:
                wname = "%s_%s_ret" % (impl_type, d["name"])
                wrapper = (wname, [("self_", impl_type),
                                   ("value", ret)])
                self.wrappers[(impl_type, d["name"])] = wrapper
                ache_ret = wname
        elif ret in ("&self", "&mutself"):
            ache_ret = impl_type
        sig = "fn %s(%s)" % (out_name, ", ".join(param_strs))
        if ache_ret != "unit":
            sig += " -> %s" % ache_ret
        sig += " {"
        lines = [sig]
        self.cur_ret = ret
        self.cur_self = (impl_type, self_kind) if impl_type \
            else None
        self.cur_wrapper = wrapper
        self.loop_value = []
        # shadow params that are assigned / mut self
        assigned = set()
        self._collect_assigned(d["body"], assigned)
        for pname, pty, sk in d["params"]:
            if pty.startswith("slice["):
                continue
            if pname in assigned or sk in ("mut", "owned_mut"):
                an = env[pname][1]
                lines.append("    let mut %s = %s" % (an, an))
        body_lines = self.emit_block(d["body"], env, 1,
                                     tail_ret=True)
        lines += body_lines
        # fallthrough
        if is_mut_method:
            if ret == "unit" or ret in ("&self", "&mutself"):
                if d["body"]["tail"] is None:
                    lines.append("    return self")
            # value mut: tail handled by emit_block tail_ret
        elif ret == "unit":
            pass
        lines.append("}")
        lines.append("")
        self.cur_self = None
        return lines

    def _collect_assigned(self, e, out):
        if isinstance(e, dict):
            if e.get("kind") == "assign":
                lhs = e["lhs"]
                while lhs["kind"] in ("field", "index"):
                    lhs = lhs["obj"]
                if lhs["kind"] == "path" and len(lhs["parts"]) == 1:
                    out.add(lhs["parts"][0])
                if lhs["kind"] == "unary" and lhs["op"] == "*":
                    inner = lhs["expr"]
                    if inner["kind"] == "path" \
                            and len(inner["parts"]) == 1:
                        out.add(inner["parts"][0])
            if e.get("kind") == "method" and e["obj"]["kind"] \
                    == "path" and len(e["obj"]["parts"]) == 1:
                # possible &mut method receiver; shadow to be safe
                out.add(e["obj"]["parts"][0])
            for v in e.values():
                self._collect_assigned(v, out)
        elif isinstance(e, list):
            for v in e:
                self._collect_assigned(v, out)

    def _is_keys_collect(self, e):
        return e["kind"] == "method" and e["name"] == "collect" \
            and e["obj"]["kind"] == "method" \
            and e["obj"]["name"] == "cloned" \
            and e["obj"]["obj"]["kind"] == "method" \
            and e["obj"]["obj"]["name"] == "keys"

    def _keys_collect_binding(self, s):
        """Name bound by a keys-collect let/assignment
        statement, or None."""
        if s["kind"] == "let" and s["name"] != "_" \
                and self._is_keys_collect(s["init"]):
            return s["name"]
        if s["kind"] == "exprstmt" \
                and s["expr"]["kind"] == "assign" \
                and s["expr"]["op"] == "=" \
                and s["expr"]["lhs"]["kind"] == "path" \
                and len(s["expr"]["lhs"]["parts"]) == 1 \
                and self._is_keys_collect(s["expr"]["rhs"]):
            return s["expr"]["lhs"]["parts"][0]
        return None

    def _is_sort_stmt(self, s, name):
        if s["kind"] != "exprstmt":
            return False
        e = s["expr"]
        return e["kind"] == "method" \
            and e["name"] in ("sort", "sort_unstable") \
            and not e["args"] \
            and e["obj"]["kind"] == "path" \
            and e["obj"]["parts"] == [name]

    def emit_block(self, block, env, indent, tail_ret=False,
                   dest=None):
        """dest: None=discard tail, 'return', or var name."""
        lines = []
        benv = dict(env)
        for idx, s in enumerate(block["stmts"]):
            # HashMap key order is randomized in Rust, so
            # keys().cloned().collect() is only converted
            # when the next statement sorts the result
            # before its order can be observed.
            bound = self._keys_collect_binding(s)
            nxt = block["stmts"][idx + 1] \
                if idx + 1 < len(block["stmts"]) else None
            if bound is not None and nxt is not None \
                    and self._is_sort_stmt(nxt, bound):
                self.allow_keys_collect += 1
                try:
                    lines += self.emit_stmt(s, benv, indent)
                finally:
                    self.allow_keys_collect -= 1
            else:
                lines += self.emit_stmt(s, benv, indent)
        tail = block["tail"]
        if tail is not None:
            if tail_ret:
                lines += self.emit_return(tail, benv, indent)
            elif dest is not None:
                lines += self.emit_to_dest(tail, dest, benv, indent)
            else:
                lines += self.emit_stmt(
                    node("exprstmt", tail["line"], expr=tail),
                    benv, indent)
        return lines

    def emit_return(self, e, env, indent):
        pad = "    " * indent
        if e is None:
            if self.cur_self and self.cur_self[1] == "mut":
                if self.cur_ret == "unit" or self.cur_ret in (
                        "&self", "&mutself"):
                    return [pad + "return self"]
                self.diag(0, "unsupported",
                          "bare return in a value-returning "
                          "&mut self method")
            return [pad + "return"]
        is_mut = self.cur_self and self.cur_self[1] == "mut"
        if self.cur_ret == "unit":
            # Tail/return expression of a unit function: run
            # it as a statement (if/match without else and
            # bare blocks are fine), then return -- for a
            # &mut self method, return the updated self.
            if e["kind"] in ("if", "match", "block", "loop",
                             "while", "for", "iflet"):
                lines = self.emit_control_stmt(e, env, indent)
            elif e["kind"] == "assign":
                lines = self.emit_assign(e, env, indent)
            else:
                outer = self.hoist
                self.hoist = []
                self.indent = indent
                code, ty = self.emit_expr(e, env)
                lines = self.flush_hoist()
                self.hoist = outer
                if ty != "unit":
                    self.diag(e["line"], "type-mismatch",
                              "returning %s from a unit "
                              "function" % ty)
                if code:
                    lines.append(pad + code)
            lines.append(pad + ("return self" if is_mut
                                else "return"))
            return lines
        if e["kind"] in ("if", "match", "block", "loop", "iflet"):
            return self.emit_to_dest(e, "return", env, indent)
        outer = self.hoist
        self.hoist = []
        self.indent = indent
        code, ty = self.emit_expr(e, env)
        lines = self.flush_hoist()
        self.hoist = outer
        if is_mut:
            if self.cur_ret in ("&self", "&mutself"):
                # returning self (possibly via expr)
                lines.append(pad + "return " + code)
                return lines
            code = self.coerce(code, ty, self.cur_ret, e["line"])
            wname = self.cur_wrapper[0]
            lines.append(pad + "return %s(self, %s)"
                         % (wname, code))
            return lines
        code = self.coerce(code, ty, self.cur_ret, e["line"])
        lines.append(pad + "return " + code)
        return lines

    def flush_hoist(self):
        lines = self.hoist
        self.hoist = []
        return lines

    def hoist_line(self, indent, text):
        self.hoist.append("    " * indent + text)

    def coerce(self, code, ty, want, line):
        if ty == want:
            return code
        if want.startswith("slice[") and ty == "vec[%s]" % want[6:-1]:
            return code
        if ty == "unit" and want == "unit":
            return code
        self.diag(line, "type-mismatch",
                  "expected %s, got %s" % (want, ty))

    # ---------- statements ----------
    def emit_stmt(self, s, env, indent):
        pad = "    " * indent
        kind = s["kind"]
        if kind == "empty":
            return []
        if kind == "let":
            return self.emit_let(s, env, indent)
        if kind == "return":
            return self.emit_return(s["expr"], env, indent)
        if kind == "break":
            if s["expr"] is not None:
                if not self.loop_value or \
                        self.loop_value[-1] is None:
                    self.diag(s["line"], "unsupported",
                              "break with a value outside a "
                              "value loop")
                dest = self.loop_value[-1]
                lines = self.emit_to_dest(s["expr"], dest, env,
                                          indent)
                lines.append(pad + "break")
                return lines
            return [pad + "break"]
        if kind == "continue":
            return [pad + "continue"]
        if kind == "exprstmt":
            e = s["expr"]
            return self.emit_expr_stmt(e, env, indent)
        self.diag(s["line"], "unsupported",
                  "statement %s is not converted" % kind)

    def emit_let(self, s, env, indent):
        pad = "    " * indent
        name = s["name"]
        want = None
        if s["ty"] is not None:
            want = self.resolve_type(s["ty"], boundary=False)
        init = s["init"]
        # container constructors needing annotation
        if init["kind"] in ("if", "match", "block", "loop",
                            "iflet"):
            if want is None:
                want = self.infer_type(init, env)
            if want is None or want == "unit":
                self.diag(s["line"], "ambiguous-type",
                          "cannot infer the type of this binding; "
                          "add a type annotation")
            if name != "_" \
                    and self._returns_mut_ref(init, want):
                self.diag(s["line"], "unsupported",
                          "binding a &mut reference is not "
                          "converted; chain the calls on the "
                          "original value")
            an = self.ache_name(name) if name != "_" \
                else self.fresh()
            # shadowing: dest temp must not clobber the old
            # binding the initializer may still read
            dest = self.fresh() if name in env else an
            lines = [pad + "let mut %s = %s"
                     % (dest, self.zero_code(want, s["line"]))]
            if (want.startswith("vec[") or want.startswith("slice[")) and want == "vec[int]":
                lines.append(pad + "truncate(%s, 0)" % dest)
            lines += self.emit_to_dest(init, dest, env, indent)
            if dest != an:
                mut = "mut " if s["mut"] else ""
                lines.append(pad + "let %s%s = %s"
                             % (mut, an, dest))
            if name != "_":
                env[name] = (want, an,
                             self._expr_tag(init, env,
                                            s["ty"]))
            return lines
        outer = self.hoist
        self.hoist = []
        self.indent = indent
        code, ty = self.emit_expr(init, env, want=want)
        lines = self.flush_hoist()
        self.hoist = outer
        if want is not None:
            if ty != want:
                # empty vec seed already typed by want
                code = self.coerce(code, ty, want, s["line"])
            ty = want
        if ty == "unit":
            if code:
                lines.append(pad + code)
            return lines
        if name != "_" and self._returns_mut_ref(init, ty):
            self.diag(s["line"], "unsupported",
                      "binding a &mut reference is not "
                      "converted; chain the calls on the "
                      "original value")
        if name == "_":
            if code:
                lines.append(pad + code)
            return lines
        an = self.ache_name(name)
        mut = "mut " if s["mut"] or ty.startswith("vec[") \
            or ty == "map[string]int" else ""
        if self._expr_tag(init, env, s["ty"]) \
                .startswith("array"):
            # Fixed arrays are Copy; the new binding must
            # not alias the source array. A reference
            # binding (ref-array tag) aliases on purpose.
            code = "copy(%s)" % code
        lines.append(pad + "let %s%s = %s" % (mut, an, code))
        env[name] = (ty, an,
                     self._expr_tag(init, env, s["ty"]))
        return lines

    def emit_expr_stmt(self, e, env, indent):
        pad = "    " * indent
        if e["kind"] in ("if", "match", "loop", "while", "for",
                         "block", "iflet"):
            return self.emit_control_stmt(e, env, indent)
        if e["kind"] == "assign":
            return self.emit_assign(e, env, indent)
        # &mut method call as statement: writeback
        if e["kind"] == "method":
            handled = self.try_mut_method_stmt(e, env, indent)
            if handled is not None:
                return handled
        outer = self.hoist
        self.hoist = []
        self.indent = indent
        code, ty = self.emit_expr(e, env)
        lines = self.flush_hoist()
        self.hoist = outer
        if code:
            lines.append(pad + code)
        return lines

    def emit_control_stmt(self, e, env, indent):
        pad = "    " * indent
        kind = e["kind"]
        if kind == "block":
            # Ache has no bare blocks; wrap so inner bindings
            # do not leak into the enclosing scope.
            return [pad + "if true {"] \
                + self.emit_block(e, env, indent + 1) \
                + [pad + "}"]
        if kind == "if":
            outer = self.hoist
            self.hoist = []
            self.indent = indent
            code, ty = self.emit_expr(e["cond"], env)
            if ty != "bool":
                self.diag(e["line"], "type-mismatch",
                          "if condition must be bool")
            lines = self.flush_hoist()
            self.hoist = outer
            lines.append(pad + "if %s {" % code)
            lines += self.emit_block(e["then"], env, indent + 1)
            if e["els"] is not None:
                if e["els"]["kind"] in ("if", "iflet"):
                    # Nested, not merged: the else-if
                    # condition's hoisted lines must run only
                    # when the outer condition was false.
                    sub = self.emit_control_stmt(e["els"], env,
                                                 indent + 1)
                    lines.append(pad + "} else {")
                    lines += sub
                    lines.append(pad + "}")
                else:
                    lines.append(pad + "} else {")
                    lines += self.emit_block(e["els"], env,
                                             indent + 1)
                    lines.append(pad + "}")
            else:
                lines.append(pad + "}")
            return lines
        if kind == "iflet":
            return self.emit_iflet(e, env, indent, dest=None)
        if kind == "while":
            outer = self.hoist
            self.hoist = []
            self.indent = indent
            code, ty = self.emit_expr(e["cond"], env)
            if ty != "bool":
                self.diag(e["line"], "type-mismatch",
                          "while condition must be bool")
            hoist = self.flush_hoist()
            self.hoist = outer
            self.loop_value.append(None)
            body = self.emit_block(e["body"], env, indent + 1)
            self.loop_value.pop()
            if not hoist:
                return [pad + "while %s {" % code] + body \
                    + [pad + "}"]
            lines = [pad + "while true {"]
            for h in hoist:
                lines.append("    " + h)
            lines.append(pad + "    if !(%s) { break }" % code)
            lines += body
            lines.append(pad + "}")
            return lines
        if kind == "loop":
            self.loop_value.append(None)
            body = self.emit_block(e["body"], env, indent + 1)
            self.loop_value.pop()
            return [pad + "while true {"] + body + [pad + "}"]
        if kind == "for":
            return self.emit_for(e, env, indent)
        if kind == "match":
            return self.emit_match_stmt(e, env, indent)
        self.diag(e["line"], "unsupported",
                  "%s is not converted" % kind)



    # ---------- destination-passing ----------
    def emit_to_dest(self, e, dest, env, indent):
        """Emit statements assigning e's value to dest (var name
        or 'return')."""
        pad = "    " * indent
        kind = e["kind"]
        if kind == "block":
            return [pad + "if true {"] \
                + self.emit_block(e, env, indent + 1, dest=dest) \
                + [pad + "}"]
        if kind == "if":
            if e["els"] is None:
                self.diag(e["line"], "unsupported",
                          "if without else used as a value is "
                          "not converted")
            outer = self.hoist
            self.hoist = []
            self.indent = indent
            code, ty = self.emit_expr(e["cond"], env)
            lines = self.flush_hoist()
            self.hoist = outer
            lines.append(pad + "if %s {" % code)
            lines += self.emit_block(e["then"], env, indent + 1,
                                     dest=dest)
            if e["els"]["kind"] in ("if", "iflet"):
                sub = self.emit_to_dest(e["els"], dest, env,
                                        indent + 1)
                lines.append(pad + "} else {")
                lines += sub
                lines.append(pad + "}")
            else:
                lines.append(pad + "} else {")
                lines += self.emit_block(e["els"], env, indent + 1,
                                         dest=dest)
                lines.append(pad + "}")
            return lines
        if kind == "iflet":
            return self.emit_iflet(e, env, indent, dest=dest)
        if kind == "loop":
            if dest == "return":
                tmp = self.fresh()
                ty = self.infer_type(e, env)
                if ty is None:
                    self.diag(e["line"], "ambiguous-type",
                              "cannot infer loop value type")
                lines = [pad + "let mut %s = %s"
                         % (tmp, self.zero_code(ty, e["line"]))]
                self.loop_value.append(tmp)
                body = self.emit_block(e["body"], env, indent + 1)
                self.loop_value.pop()
                lines.append(pad + "while true {")
                lines += body
                lines.append(pad + "}")
                lines += self.emit_return(
                    node("path", e["line"], parts=[tmp]),
                    dict(env, **{tmp: (ty, tmp)}), indent)
                return lines
            self.loop_value.append(dest)
            body = self.emit_block(e["body"], env, indent + 1)
            self.loop_value.pop()
            return [pad + "while true {"] + body + [pad + "}"]
        if kind == "match":
            return self.emit_match_dest(e, dest, env, indent)
        # plain expression
        if dest == "return":
            return self.emit_return(e, env, indent)
        outer = self.hoist
        self.hoist = []
        self.indent = indent
        code, ty = self.emit_expr(e, env)
        lines = self.flush_hoist()
        self.hoist = outer
        if ty == "unit":
            # unit arm/branch: nothing to assign
            if code:
                lines.append(pad + code)
            return lines
        if self._array_tag(e, env):
            # Copy, not alias (see _array_tag).
            code = "copy(%s)" % code
        lines.append(pad + "%s = %s" % (dest, code))
        return lines

    def infer_type(self, e, env):
        kind = e["kind"]
        if kind == "block":
            if e["tail"] is not None:
                benv = dict(env)
                for s in e["stmts"]:
                    if s["kind"] == "let":
                        if s["ty"] is not None:
                            benv[s["name"]] = (
                                self.resolve_type(s["ty"],
                                                  boundary=False),
                                s["name"],
                                self._expr_tag(s["init"], benv,
                                               s["ty"]))
                        else:
                            ty = self.infer_type(s["init"], benv)
                            if ty is not None:
                                benv[s["name"]] = (
                                    ty, s["name"],
                                    self._expr_tag(s["init"],
                                                   benv))
                return self.infer_type(e["tail"], benv)
            return "unit"
        if kind == "if":
            return self.infer_type(e["then"], env)
        if kind == "match":
            for arm in e["arms"]:
                ty = self.infer_type(arm["body"], env)
                if ty is not None:
                    return ty
            return None
        if kind == "loop":
            # find break value
            found = []

            def walk(x):
                if isinstance(x, dict):
                    if x.get("kind") == "break" \
                            and x.get("expr") is not None:
                        found.append(x["expr"])
                    for v in x.values():
                        walk(v)
                elif isinstance(x, list):
                    for v in x:
                        walk(v)
            walk(e["body"])
            if found:
                return self.infer_type(found[0], env)
            return "unit"
        # try emitting into scratch to learn type
        save_hoist = self.hoist
        save_helpers = set(self.helpers)
        save_diags = len(self.diags)
        self.hoist = []
        try:
            code, ty = self.emit_expr(e, env)
        except Refuse:
            self.hoist = save_hoist
            self.helpers = save_helpers
            del self.diags[save_diags:]
            return None
        self.hoist = save_hoist
        return ty

    def emit_iflet(self, e, env, indent, dest):
        # Only: if let Some(v) = map.get(k) / vec.get(i)
        pat = e["pat"]
        scrut = e["scrut"]
        ok = pat["kind"] == "pvariant" \
            and pat["parts"][-1] == "Some" \
            and pat["binders"] and len(pat["binders"]) == 1 \
            and scrut["kind"] == "method" \
            and scrut["name"] in ("get",)
        if not ok:
            self.diag(e["line"], "unsupported",
                      "if let is not converted except "
                      "if let Some(v) = map.get(k)")
        binder = pat["binders"][0]
        if binder["kind"] not in ("pbind", "pwild", "pref"):
            self.diag(e["line"], "unsupported",
                      "if let pattern is not converted")
        pad = "    " * indent
        outer = self.hoist
        self.hoist = []
        self.indent = indent
        obj_code, obj_ty = self.emit_expr(scrut["obj"], env)
        obj_code = self.temp_if_needed(obj_code, mut=True)
        self._allow_usize_arith(scrut["args"][0])
        arg_code, _ = self.emit_expr(scrut["args"][0], env)
        arg_code = self.temp_if_needed(arg_code)
        lines = self.flush_hoist()
        self.hoist = outer
        if obj_ty == "map[string]int":
            cond = "map_has(%s, %s)" % (obj_code, arg_code)
            val = "map_get(%s, %s)" % (obj_code, arg_code)
            val_ty = "int"
        elif (obj_ty.startswith("vec[") or obj_ty.startswith("slice[")):
            cond = "(%s >= 0 && %s < len(%s))" % (arg_code,
                                                  arg_code,
                                                  obj_code)
            val = "%s[%s]" % (obj_code, arg_code)
            val_ty = obj_ty[4:-1]
        else:
            self.diag(e["line"], "unsupported",
                      "if let Some only converts for map/vec get")
        const_pat = self._const_pattern(binder)
        if const_pat is not None:
            code, ty = const_pat
            if ty != val_ty:
                self.diag(e["line"], "type-mismatch",
                          "constant pattern of type %s against "
                          "%s" % (ty, val_ty))
            cond = "(%s && %s == %s)" % (cond, val, code)
        lines.append(pad + "if %s {" % cond)
        benv = dict(env)
        if const_pat is not None:
            pass
        elif binder["kind"] == "pbind":
            an = self.ache_name(binder["name"])
            lines.append(pad + "    let %s = %s" % (an, val))
            benv[binder["name"]] = (
                val_ty, an,
                "usize" if self._is_vec_usize_expr(
                    scrut["obj"], env) else "")
        elif binder["kind"] == "pref" \
                and binder["inner"]["kind"] == "pbind":
            nm = binder["inner"]["name"]
            an = self.ache_name(nm)
            lines.append(pad + "    let %s = %s" % (an, val))
            benv[nm] = (
                val_ty, an,
                "usize" if self._is_vec_usize_expr(
                    scrut["obj"], env) else "")
        if dest is None:
            lines += self.emit_block(e["then"], benv, indent + 1)
        else:
            lines += self.emit_block(e["then"], benv, indent + 1,
                                     dest=dest)
        if e["els"] is not None:
            if e["els"]["kind"] in ("if", "iflet"):
                sub = self.emit_control_stmt(
                    e["els"], env, indent + 1) \
                    if dest is None else \
                    self.emit_to_dest(e["els"], dest, env,
                                      indent + 1)
                lines.append(pad + "} else {")
                lines += sub
                lines.append(pad + "}")
            else:
                lines.append(pad + "} else {")
                if dest is None:
                    lines += self.emit_block(e["els"], env,
                                             indent + 1)
                else:
                    lines += self.emit_block(e["els"], env,
                                             indent + 1, dest=dest)
                lines.append(pad + "}")
        else:
            lines.append(pad + "}")
        return lines

    # ---------- for ----------
    def emit_for(self, e, env, indent):
        pad = "    " * indent
        pat = e["pat"]
        it = e["iter"]
        # unwrap &vec / vec.iter() / vec.clone() no; bytes()
        bytes_of = None
        if it["kind"] == "method" and it["name"] == "bytes":
            bytes_of = it["obj"]
            it = None
        elif it["kind"] == "ref":
            it = it["expr"]
        elif it["kind"] == "method" and it["name"] in (
                "iter", "into_iter"):
            it = it["obj"]
        elif it["kind"] == "method" and it["name"] in (
                "rev", "step_by"):
            pass  # handled in range chain below
        # range chain: (lo..hi).rev() / .step_by(k), in
        # either order -- the order matters: step_by().rev()
        # steps from lo then reverses, rev().step_by() steps
        # down from hi.
        ops = []  # outermost first
        base = it
        while base is not None and base["kind"] == "method" \
                and base["name"] in ("rev", "step_by"):
            ops.append(base)
            base = base["obj"]
            if base["kind"] == "ref":
                base = base["expr"]
        if base is not None and base["kind"] == "range":
            return self.emit_for_range(e, base, ops, env, indent)
        if ops:
            self.diag(e["line"], "unsupported",
                      "rev/step_by only convert on ranges")
        if bytes_of is not None:
            outer = self.hoist
            self.hoist = []
            self.indent = indent
            code, ty = self.emit_expr(bytes_of, env)
            lines = self.flush_hoist()
            self.hoist = outer
            if ty != "string":
                self.diag(e["line"], "type-mismatch",
                          "bytes() needs a string")
            tmp = self.fresh()
            lines.append(pad + "let mut %s = %s" % (tmp, code))
            idx = self.fresh()
            benv = dict(env)
            lines.append(pad + "for %s in 0..len(%s) {"
                         % (idx, tmp))
            if pat["kind"] == "pbind":
                an = self.ache_name(pat["name"])
                lines.append(pad + "    let %s = byte_at(%s, %s)"
                             % (an, tmp, idx))
                benv[pat["name"]] = ("int", an, "")
            self.loop_value.append(None)
            lines += self.emit_block(e["body"], benv, indent + 1)
            self.loop_value.pop()
            lines.append(pad + "}")
            return lines
        # container iteration
        if it is None:
            self.diag(e["line"], "unsupported",
                      "for iterable is not converted")
        if it["kind"] == "method" and it["name"] in (
                "keys", "values", "iter"):
            self.diag(e["line"], "map-order",
                      "iterating a HashMap is not converted "
                      "(Rust order is randomized); collect keys, "
                      "sort them, then iterate")
        outer = self.hoist
        self.hoist = []
        self.indent = indent
        code, ty = self.emit_expr(it, env)
        lines = self.flush_hoist()
        self.hoist = outer
        if ty == "map[string]int":
            self.diag(e["line"], "map-order",
                      "iterating a HashMap is not converted "
                      "(Rust order is randomized); collect keys, "
                      "sort them, then iterate")
        if not (ty.startswith("vec[") or ty.startswith("slice[")):
            self.diag(e["line"], "unsupported",
                      "for over %s is not converted; use a range "
                      "or a Vec" % ty)
        elem_ty = ty[4:-1]
        benv = dict(env)
        var = self.fresh()
        lines.append(pad + "for %s in %s {" % (var, code))
        inner_pat = pat
        if inner_pat["kind"] == "pref":
            inner_pat = inner_pat["inner"]
        if inner_pat["kind"] == "pbind":
            an = self.ache_name(inner_pat["name"])
            lines.append(pad + "    let %s = %s" % (an, var))
            benv[inner_pat["name"]] = (
                elem_ty, an,
                "usize" if self._is_vec_usize_expr(it, env)
                else "")
        elif inner_pat["kind"] != "pwild":
            self.diag(e["line"], "unsupported",
                      "for pattern is not converted")
        self.loop_value.append(None)
        lines += self.emit_block(e["body"], benv, indent + 1)
        self.loop_value.pop()
        lines.append(pad + "}")
        return lines

    def emit_for_range(self, e, rng, ops, env, indent):
        pad = "    " * indent
        pat = e["pat"]
        if pat["kind"] not in ("pbind", "pwild"):
            self.diag(e["line"], "unsupported",
                      "for pattern is not converted")
        # ops outermost-first; application order is reversed.
        applied = list(reversed(ops))
        names = [o["name"] for o in applied]
        if names.count("rev") > 1 or names.count("step_by") > 1:
            self.diag(e["line"], "unsupported",
                      "repeated rev/step_by is not converted")
        rev = "rev" in names
        step_node = None
        for o in applied:
            if o["name"] == "step_by":
                step_node = o["args"][0]
        # step_by().rev(): step from lo, then reverse.
        step_then_rev = names == ["step_by", "rev"]
        outer = self.hoist
        self.hoist = []
        self.indent = indent
        lo_code, _ = self.emit_expr(rng["lo"], env)
        hi_code, _ = self.emit_expr(rng["hi"], env)
        step_code = None
        if step_node is not None:
            step_code, _ = self.emit_expr(step_node, env)
        lines = self.flush_hoist()
        self.hoist = outer
        benv = dict(env)
        incl = rng["inclusive"]
        if not rev and step_node is None and not incl:
            var = self.fresh()
            lines.append(pad + "for %s in %s..%s {"
                         % (var, lo_code, hi_code))
            if pat["kind"] == "pbind":
                an = self.ache_name(pat["name"])
                lines.append(pad + "    let %s = %s" % (an, var))
                benv[pat["name"]] = (
                    "int", an,
                    "usize" if self._is_usize_expr(
                        rng["lo"], env)
                    or self._is_usize_expr(rng["hi"], env)
                    else "")
            self.loop_value.append(None)
            lines += self.emit_block(e["body"], benv, indent + 1)
            self.loop_value.pop()
            lines.append(pad + "}")
            return lines
        # General form: explicit cur/done state so endpoints
        # at i64::MIN/MAX never overflow. Advance happens
        # before the body (after binding cur_v) so continue
        # still advances.
        lo = self.fresh()
        hi = self.fresh()
        cur = self.fresh()
        done = self.fresh()
        lines.append(pad + "let mut %s = %s" % (lo, lo_code))
        lines.append(pad + "let mut %s = %s" % (hi, hi_code))
        st = None
        if step_code is not None:
            st = self.fresh()
            lines.append(pad + "let mut %s = %s" % (st, step_code))
            lines.append(pad + "if %s == 0 {" % st)
            lines.append(pad + "    eprint(\"step_by(0)\")")
            lines.append(pad + "    exit(101)")
            lines.append(pad + "}")
        # A negative step only arises from a usize cast of a
        # negative value: a huge step, so at most one term.
        if pat["kind"] == "pbind":
            an = self.ache_name(pat["name"])
            benv[pat["name"]] = (
                "int", an,
                "usize" if self._is_usize_expr(
                    rng["lo"], env)
                or self._is_usize_expr(rng["hi"], env)
                else "")
        else:
            an = None
        self.loop_value.append(None)
        body = self.emit_block(e["body"], benv, indent + 1)
        self.loop_value.pop()
        empty = "%s > %s" % (lo, hi) if incl \
            else "%s >= %s" % (lo, hi)
        lines.append(pad + "let mut %s = %s" % (done, empty))
        if step_then_rev:
            # cur = last term <= end; end is hi (inclusive)
            # or hi - 1 (exclusive, safe when non-empty).
            end = hi if incl else "(%s - 1)" % hi
            if st is not None:
                self.helper("rs_range_last")
                lines.append(
                    pad + "let mut %s = %s" % (cur, lo))
                lines.append(
                    pad + "if !%s && %s > 0 { %s = "
                    "rs_range_last(%s, %s, %s) }"
                    % (done, st, cur, lo, end, st))
            else:
                lines.append(pad + "let mut %s = %s"
                             % (cur, end))
        elif rev:
            start = hi if incl else "(%s - 1)" % hi
            lines.append(pad + "let mut %s = %s" % (cur, lo))
            lines.append(pad + "if !%s { %s = %s }"
                         % (done, cur, start))
        else:
            lines.append(pad + "let mut %s = %s" % (cur, lo))
        lines.append(pad + "while !%s {" % done)
        lines.append(pad + "    let %s_v = %s" % (cur, cur))
        # advance
        adv = []
        if rev:
            # descending toward lo
            adv.append("if %s == %s { %s = true }"
                       % (cur, lo, done))
            if st is None:
                adv.append("else { %s -= 1 }" % cur)
            else:
                adv.append("else if %s < 0 { %s = true }"
                           % (st, done))
                # cur - st underflows only past lo: done.
                adv.append(
                    "else if %s < (0 - 9223372036854775807 - 1) "
                    "+ %s { %s = true }" % (cur, st, done))
                adv.append("else { %s -= %s }" % (cur, st))
                adv.append("if !%s && %s < %s { %s = true }"
                           % (done, cur, lo, done))
        else:
            end_test = "%s == %s" % (cur, hi) if incl \
                else "%s + 1 == %s" % (cur, hi)
            adv.append("if %s { %s = true }" % (end_test, done))
            if st is None:
                adv.append("else { %s += 1 }" % cur)
            else:
                adv.append("else if %s < 0 { %s = true }"
                           % (st, done))
                # cur + st overflows only past hi: done.
                adv.append(
                    "else if %s > 9223372036854775807 - %s "
                    "{ %s = true }" % (cur, st, done))
                adv.append("else { %s += %s }" % (cur, st))
                past = "%s > %s" % (cur, hi) if incl \
                    else "%s >= %s" % (cur, hi)
                adv.append("if !%s && %s { %s = true }"
                           % (done, past, done))
        for a in adv:
            lines.append(pad + "    " + a)
        if an:
            lines.append(pad + "    let %s = %s_v" % (an, cur))
        lines += body
        lines.append(pad + "}")
        return lines

    # ---------- match ----------
    def _const_pattern(self, pat):
        """(code, type) if pat is a constant pattern: an
        identifier naming a const, or Type::CONST. In Rust
        such a pattern matches only that value; it does
        not bind a new variable."""
        if pat["kind"] == "pbind" \
                and pat["name"] in self.consts:
            return pat["name"], self.consts[pat["name"]]
        if pat["kind"] == "pvariant" \
                and len(pat["parts"]) == 2 \
                and not pat["binders"]:
            type_name, member = pat["parts"]
            if type_name == "Self" and self.cur_self:
                type_name = self.cur_self[0]
            assoc = "%s_%s" % (type_name, member)
            if assoc in self.consts:
                return assoc, self.consts[assoc]
        return None

    def pattern_test(self, pat, scrut_code, scrut_ty, env):
        """Returns (test_code or None for wildcard, binder env
        additions [(name, ty, ache_name, value_code)]).
        Only scalar scrutinees; enum handled separately."""
        kind = pat["kind"]
        if kind == "pwild":
            return None, []
        const_pat = self._const_pattern(pat)
        if const_pat is not None:
            code, ty = const_pat
            if ty != scrut_ty:
                self.diag(pat["line"], "type-mismatch",
                          "constant pattern of type %s against "
                          "%s" % (ty, scrut_ty))
            return "(%s == %s)" % (scrut_code, code), []
        if kind == "pbind":
            return None, [(pat["name"], scrut_ty,
                           self.ache_name(pat["name"]), scrut_code)]
        if kind == "plit":
            tok = pat["tok"]
            if tok.kind == "num":
                code, _ = self.num_literal(tok, pat["line"])
                if pat["neg"]:
                    code = "(-%s)" % code
            elif tok.kind == "str":
                code = ache_str(tok.val)
            elif tok.kind == "char":
                if len(tok.val) != 1 or ord(tok.val) > 127:
                    self.diag(pat["line"], "unsupported",
                              "non-ASCII char literals are not "
                              "converted")
                code = str(ord(tok.val))
            else:
                code = "true" if tok.val == "true" else "false"
            return "(%s == %s)" % (scrut_code, code), []
        if kind == "pvariant":
            self.diag(pat["line"], "unsupported",
                      "variant pattern on a non-enum value")
        self.diag(pat["line"], "unsupported",
                  "pattern is not converted")

    def emit_match_dest(self, e, dest, env, indent):
        pad = "    " * indent
        outer = self.hoist
        self.hoist = []
        self.indent = indent
        scrut_code, scrut_ty = self.emit_expr(e["scrut"], env)
        lines = self.flush_hoist()
        self.hoist = outer
        if scrut_ty in self.enums:
            # Ache match expression; arms must be expressions.
            # Block arms -> helper extraction.
            arm_strs = []
            result_ty = None
            for arm in e["arms"]:
                for pat in arm["pats"]:
                    pat_str, benv = self.enum_pattern(
                        pat, scrut_ty, env)
                    body = arm["body"]
                    if body["kind"] == "block":
                        code, ty = self.arm_helper(body, benv,
                                                   env, arm)
                    else:
                        saved = self.hoist
                        self.hoist = []
                        self.indent = indent
                        code, ty = self.emit_expr(body, benv)
                        arm_hoist = self.hoist
                        self.hoist = saved
                        if arm_hoist:
                            # hoist inside arm impossible; use
                            # helper extraction instead
                            code, ty = self.arm_helper_expr(
                                body, benv, env, arm)
                    if result_ty is None:
                        result_ty = ty
                    arm_strs.append("        %s => %s"
                                    % (pat_str, code))
            match_code = "match %s {\n%s\n    }" % (
                scrut_code, ",\n".join(arm_strs))
            if dest == "return":
                # emit_return would re-emit; do manually
                if self.cur_self and self.cur_self[1] == "mut" \
                        and self.cur_ret not in ("unit", "&self",
                                                 "&mutself"):
                    wname = self.cur_wrapper[0]
                    lines.append(pad + "return %s(self, %s)"
                                 % (wname, match_code))
                elif self.cur_ret == "unit" and dest == "return":
                    lines.append(pad + match_code)
                else:
                    lines.append(pad + "return " + match_code)
            else:
                lines.append(pad + "%s = %s" % (dest, match_code))
            return lines
        # scalar scrutinee: if/else chain
        tmp = self.fresh()
        lines.append(pad + "let mut %s = %s" % (tmp, scrut_code))
        first = True
        has_wild = False
        for arm in e["arms"]:
            tests = []
            binders = []
            wild = False
            for pat in arm["pats"]:
                test, binds = self.pattern_test(pat, tmp, scrut_ty,
                                                env)
                if test is None:
                    wild = True
                else:
                    tests.append(test)
                binders += binds
            benv = dict(env)
            bind_lines = []
            scrut_tag = "usize" if self._is_usize_expr(
                e["scrut"], env) else ""
            for nm, ty, an, val in binders:
                if nm in env:
                    # A wildcard-first arm binds at this
                    # level, not inside an if: rename so the
                    # binder cannot clobber the outer binding.
                    an = self.fresh()
                bind_lines.append(pad + "    let %s = %s"
                                  % (an, val))
                benv[nm] = (ty, an, scrut_tag)
            if wild and not tests:
                has_wild = True
                if first:
                    lines += bind_lines
                    lines += self.arm_body_dest(arm["body"], dest,
                                                benv, indent)
                    return lines
                lines.append(pad + "} else {")
                lines += bind_lines
                lines += self.arm_body_dest(arm["body"], dest,
                                            benv, indent + 1)
                lines.append(pad + "}")
                return lines
            cond = " || ".join(tests)
            if first:
                lines.append(pad + "if %s {" % cond)
                first = False
            else:
                lines.append(pad + "} else if %s {" % cond)
            lines += bind_lines
            lines += self.arm_body_dest(arm["body"], dest, benv,
                                        indent + 1)
        if not has_wild:
            if scrut_ty == "bool" and len(e["arms"]) >= 2:
                lines.append(pad + "}")
                return lines
            lines.append(pad + "} else {")
            lines.append(pad + "    eprint(\"non-exhaustive "
                         "match\")")
            lines.append(pad + "    exit(101)")
            lines.append(pad + "}")
        return lines

    def arm_body_dest(self, body, dest, env, indent):
        if body["kind"] == "block":
            return self.emit_block(body, env, indent, dest=dest)
        return self.emit_to_dest(body, dest, env, indent)

    def enum_pattern(self, pat, enum_name, env):
        variants = dict(self.enums[enum_name])
        if pat["kind"] == "pwild":
            return "_", dict(env)
        if pat["kind"] == "pbind":
            self.diag(pat["line"], "unsupported",
                      "binding the whole enum value in a pattern "
                      "is not converted; use _")
        if pat["kind"] != "pvariant":
            self.diag(pat["line"], "unsupported",
                      "pattern is not converted for enum match")
        vname = pat["parts"][-1]
        if vname not in variants:
            self.diag(pat["line"], "unknown-name",
                      "unknown variant %s of %s"
                      % (vname, enum_name))
        payload = variants[vname]
        benv = dict(env)
        if payload is None:
            if pat["binders"]:
                self.diag(pat["line"], "type-mismatch",
                          "variant %s takes no payload" % vname)
            return "%s.%s" % (enum_name, vname), benv
        binders = pat["binders"] or []
        if len(binders) != 1:
            self.diag(pat["line"], "type-mismatch",
                      "variant %s takes one payload" % vname)
        b = binders[0]
        if b["kind"] == "pwild":
            return "%s.%s(_)" % (enum_name, vname), benv
        if b["kind"] == "pref":
            b = b["inner"]
        if self._const_pattern(b) is not None:
            self.diag(pat["line"], "unsupported",
                      "constant patterns inside enum variants "
                      "are not converted; match the payload "
                      "against the constant in the arm body")
        if b["kind"] != "pbind":
            self.diag(pat["line"], "unsupported",
                      "nested patterns are not converted")
        an = self.ache_name(b["name"])
        benv[b["name"]] = (payload, an, "")
        return "%s.%s(%s)" % (enum_name, vname, an), benv

    def _free_vars(self, e, env, bound):
        found = {}

        def walk(x, bound):
            if isinstance(x, dict):
                k = x.get("kind")
                if k == "path" and len(x["parts"]) == 1:
                    nm = x["parts"][0]
                    if nm in env and nm not in bound \
                            and nm not in self.consts:
                        found[nm] = env[nm]
                    return
                if k == "let":
                    walk(x["init"], bound)
                    walk_rest(x, bound | {x["name"]})
                    return
                if k == "for":
                    walk(x["iter"], bound)
                    nb = set(bound)
                    pat = x["pat"]
                    if pat["kind"] == "pbind":
                        nb.add(pat["name"])
                    elif pat["kind"] == "pref" and \
                            pat["inner"]["kind"] == "pbind":
                        nb.add(pat["inner"]["name"])
                    walk(x["body"], nb)
                    return
                walk_rest(x, bound)
            elif isinstance(x, list):
                for v in x:
                    walk(v, bound)

        def walk_rest(x, bound):
            for key, v in x.items():
                if key in ("kind", "line"):
                    continue
                walk(v, bound)
        walk(e, bound)
        return found

    def arm_helper(self, block, benv, env, arm):
        return self._arm_helper(block, benv, env, arm,
                                is_block=True)

    def arm_helper_expr(self, expr, benv, env, arm):
        return self._arm_helper(expr, benv, env, arm,
                                is_block=False)

    def _arm_helper(self, body, benv, env, arm, is_block):
        # binder names are those in benv not in env
        binder_names = [n for n in benv if n not in env]
        free = self._free_vars(body, benv, set())
        # The helper receives captures by value, so any
        # mutation of a captured variable (assignment, a
        # &mut method, push_str/push/insert/...) would be
        # silently lost. Refuse those arms, and any return
        # (it would return from the helper, not the fn).
        bad = []
        mut_methods = {
            "push_str", "push", "clear", "insert", "remove",
            "sort", "sort_unstable", "reverse", "swap",
            "truncate", "entry",
        }

        def root_of(x):
            while x["kind"] in ("field", "index"):
                x = x["obj"]
            if x["kind"] == "unary" and x["op"] == "*":
                return root_of(x["expr"])
            if x["kind"] == "method":
                return root_of(x["obj"])
            if x["kind"] == "path" and len(x["parts"]) == 1:
                return x["parts"][0]
            return None

        def pat_names(pat):
            names = set()
            if pat["kind"] == "pbind":
                names.add(pat["name"])
            for b in pat.get("binders") or []:
                names |= pat_names(b)
            if pat["kind"] == "pref":
                names |= pat_names(pat["inner"])
            for el in pat.get("elems") or []:
                names |= pat_names(el)
            return names

        def captured(nm, bound):
            return nm is not None and nm in free \
                and nm not in binder_names and nm not in bound

        def walk(x, bound, loops):
            if isinstance(x, list):
                for v in x:
                    walk(v, bound, loops)
                return
            if not isinstance(x, dict):
                return
            k = x.get("kind")
            if k == "block":
                b = set(bound)
                for stmt in x["stmts"]:
                    walk(stmt, b, loops)
                    if stmt["kind"] == "let":
                        b.add(stmt["name"])
                if x["tail"] is not None:
                    walk(x["tail"], b, loops)
                return
            if k == "let":
                walk(x["init"], bound, loops)
                return
            if k == "for":
                walk(x["iter"], bound, loops)
                walk(x["body"], bound | pat_names(x["pat"]),
                     loops + 1)
                return
            if k in ("while", "loop"):
                for v in x.values():
                    walk(v, bound, loops + 1)
                return
            if k == "match":
                walk(x["scrut"], bound, loops)
                for arm in x["arms"]:
                    b = set(bound)
                    for pat in arm["pats"]:
                        b |= pat_names(pat)
                    walk(arm["body"], b, loops)
                return
            if k == "iflet":
                walk(x["scrut"], bound, loops)
                walk(x["then"], bound | pat_names(x["pat"]),
                     loops)
                if x["els"] is not None:
                    walk(x["els"], bound, loops)
                return
            if k == "return":
                bad.append("return")
            if k in ("break", "continue") and loops == 0:
                bad.append(k)
            if k == "assign" and captured(root_of(x["lhs"]),
                                           bound):
                bad.append("assign-captured")
            if k == "method":
                nm = root_of(x["obj"])
                if captured(nm, bound):
                    ty = free[nm][0]
                    m = self.methods.get((ty, x["name"]))
                    if x["name"] in mut_methods or \
                            (m and m["self_kind"] == "mut"):
                        bad.append("mutate-captured")
            for key, v in x.items():
                if key in ("kind", "line"):
                    continue
                walk(v, bound, loops)
        walk(body, set(), 0)
        if bad:
            self.diag(arm["line"], "unsupported",
                      "match arm with %s is not converted; "
                      "restructure with if/else" % bad[0])
        params = []
        for nm in sorted(free):
            ty, an = free[nm][0], free[nm][1]
            tag = free[nm][2] if len(free[nm]) > 2 else ""
            if (ty.startswith("vec[") or
                    ty.startswith("slice[")) or \
                    ty == "map[string]int":
                self.diag(arm["line"], "unsupported",
                          "match arm capturing a container is "
                          "not converted")
            params.append((nm, ty, an, tag))
        hname = "rs_arm%d" % (len(self.arm_helpers) + 1)
        # determine result type
        if is_block:
            result_ty = self.infer_type(body, benv)
        else:
            result_ty = self.infer_type(body, benv)
        if result_ty is None or result_ty == "unit":
            result_ty = "int"
            dummy = True
        else:
            dummy = False
        save_ret = self.cur_ret
        save_self = self.cur_self
        self.cur_ret = result_ty if not dummy else "unit"
        self.cur_self = None
        henv = {nm: (ty, an, tag)
                for nm, ty, an, tag in params}
        if is_block:
            body_lines = self.emit_block(body, henv, 1,
                                         tail_ret=not dummy)
            if dummy and body["tail"] is not None:
                pass
        else:
            body_lines = self.emit_return(body, henv, 1) \
                if not dummy else \
                self.emit_expr_stmt(body, henv, 1)
        self.cur_ret = save_ret
        self.cur_self = save_self
        sig = "fn %s(%s) -> %s {" % (
            hname,
            ", ".join("%s: %s" % (an, ty)
                      for _, ty, an, _ in params),
            result_ty)
        hlines = [sig] + body_lines
        if dummy:
            hlines.append("    return 0")
        hlines.append("}")
        hlines.append("")
        self.arm_helpers += hlines
        call = "%s(%s)" % (hname, ", ".join(
            free[nm][1] for nm, _, _, _ in params))
        return call, result_ty

    def emit_match_stmt(self, e, env, indent):
        # statement match: dest is a dummy temp if arms have
        # values; unit arms go through dest chain / helpers
        outer = self.hoist
        self.hoist = []
        self.indent = indent
        scrut_code, scrut_ty = self.emit_expr(e["scrut"], env)
        self.hoist = outer
        if scrut_ty in self.enums:
            tmp = self.fresh()
            # result type from first arm
            ty = None
            for arm in e["arms"]:
                ty = self.infer_type(arm["body"], env)
                if ty is not None:
                    break
            if ty is None or ty == "unit":
                ty = "int"
            pad = "    " * indent
            lines = [pad + "let mut %s = %s"
                     % (tmp, self.zero_code(ty, e["line"]))]
            lines += self.emit_match_dest(e, tmp, env, indent)
            return lines
        tmp = self.fresh()
        pad = "    " * indent
        ty = None
        for arm in e["arms"]:
            ty = self.infer_type(arm["body"], env)
            if ty is not None and ty != "unit":
                break
        if ty is None or ty == "unit":
            # unit arms: dest chain with dummy int dest; arm
            # bodies are blocks/statements
            lines = [pad + "let mut %s = 0" % tmp]
            lines += self.emit_match_dest(e, tmp, env, indent)
            return lines
        lines = [pad + "let mut %s = %s"
                 % (tmp, self.zero_code(ty, e["line"]))]
        lines += self.emit_match_dest(e, tmp, env, indent)
        return lines

    # ---------- assignment ----------
    def place_code(self, lhs, env):
        """Returns (code, type, root_name or None)"""
        if lhs["kind"] == "path" and len(lhs["parts"]) == 1:
            nm = lhs["parts"][0]
            if nm not in env:
                self.diag(lhs["line"], "unknown-name",
                          "undefined name %s" % nm)
            ty, an = env[nm][0], env[nm][1]
            return an, ty, nm
        if lhs["kind"] == "field":
            code, ty, root = self.place_code(lhs["obj"], env)
            if ty in self.structs:
                fields = dict(self.structs[ty])
                if lhs["name"] not in fields:
                    self.diag(lhs["line"], "unknown-field",
                              "struct %s has no field %s"
                              % (ty, lhs["name"]))
                return "%s.%s" % (code, lhs["name"]), \
                    fields[lhs["name"]], root
            self.diag(lhs["line"], "type-mismatch",
                      "field access on non-struct %s" % ty)
        if lhs["kind"] == "index":
            code, ty, root = self.place_code(lhs["obj"], env)
            self._allow_usize_arith(lhs["idx"])
            idx_code, _ = self.emit_expr(lhs["idx"], env)
            if (ty.startswith("vec[") or ty.startswith("slice[")):
                idx_code = self.temp_if_needed(idx_code)
                self.panic_guard(
                    "%s >= 0 && %s < len(%s)"
                    % (idx_code, idx_code, code),
                    "index out of bounds")
                return "%s[%s]" % (code, idx_code), ty[4:-1], root
            if ty == "map[string]int":
                self.diag(lhs["line"], "unsupported",
                          "map index assignment is not converted; "
                          "use insert")
            self.diag(lhs["line"], "type-mismatch",
                      "indexing non-container %s" % ty)
        if lhs["kind"] == "unary" and lhs["op"] == "*":
            # *m.entry(k).or_insert(v) handled in emit_assign;
            # *place where place is &mut local: refuse
            self.diag(lhs["line"], "unsupported",
                      "assignment through a reference is not "
                      "converted")
        self.diag(lhs["line"], "unsupported",
                  "assignment target is not converted")

    def place_type(self, lhs, env):
        """Type of a place without emitting anything."""
        if lhs["kind"] == "path" and len(lhs["parts"]) == 1:
            nm = lhs["parts"][0]
            return env[nm][0] if nm in env else None
        if lhs["kind"] == "field":
            ty = self.place_type(lhs["obj"], env)
            if ty in self.structs:
                return dict(self.structs[ty]).get(lhs["name"])
            return None
        if lhs["kind"] == "index":
            ty = self.place_type(lhs["obj"], env)
            if ty and (ty.startswith("vec[") or ty.startswith("slice[")):
                return ty[4:-1]
            if ty == "map[string]int":
                return "int"
            return None
        return None

    def try_place(self, obj, env):
        """place_code, or None if obj is not a place (rolling
        back any diagnostics/hoist from the attempt)."""
        if obj["kind"] not in ("path", "field", "index"):
            return None
        saved_hoist = self.hoist
        saved_diags = len(self.diags)
        self.hoist = []
        try:
            place, ty, root = self.place_code(obj, env)
        except Refuse:
            self.hoist = saved_hoist
            del self.diags[saved_diags:]
            return None
        hoist = self.hoist
        self.hoist = saved_hoist + hoist
        return place, ty, root

    def emit_assign(self, e, env, indent):
        pad = "    " * indent
        lhs = e["lhs"]
        # *counts.entry(k).or_insert(v) += x / = x
        if lhs["kind"] == "unary" and lhs["op"] == "*":
            inner = lhs["expr"]
            if inner["kind"] == "method" \
                    and inner["name"] == "or_insert" \
                    and inner["obj"]["kind"] == "method" \
                    and inner["obj"]["name"] == "entry":
                return self.emit_entry_assign(e, inner, env, indent)
            self.diag(e["line"], "unsupported",
                      "assignment through a reference is not "
                      "converted")
        outer = self.hoist
        self.hoist = []
        self.indent = indent
        # Rust evaluates the RHS before the place.
        want = self.place_type(lhs, env)
        rhs_code, rhs_ty = self.emit_expr(e["rhs"], env,
                                          want=want)
        if e["op"] != "=" or lhs["kind"] == "index":
            rhs_code = self.temp_if_needed(rhs_code)
        place, ty, root = self.place_code(lhs, env)
        lines = self.flush_hoist()
        self.hoist = outer
        op = e["op"]
        if op != "=" and self._is_usize_expr(lhs, env):
            self.diag(e["line"], "unsupported",
                      "usize arithmetic is not converted "
                      "(underflow/overflow past int64); "
                      "cast to i64 first")
        if op == "=":
            rhs_code = self.coerce(rhs_code, rhs_ty, ty,
                                   e["line"])
            if self._array_tag(e["rhs"], env):
                # Copy, not alias (see _array_tag).
                rhs_code = "copy(%s)" % rhs_code
            lines.append(pad + "%s = %s" % (place, rhs_code))
            return lines
        base_op = op[:-1]
        if ty == "string" and base_op == "+":
            lines.append(pad + "%s = %s + %s"
                         % (place, place, rhs_code))
            return lines
        if ty == "int" and base_op in ("/", "%"):
            self.helper("rs_div" if base_op == "/" else "rs_rem")
            fn = "rs_div" if base_op == "/" else "rs_rem"
            lines.append(pad + "%s = %s(%s, %s)"
                         % (place, fn, place, rhs_code))
            return lines
        if ty == "int" and base_op in ("<<", ">>"):
            self.helper("rs_shl")
            fn = "rs_shl" if base_op == "<<" else "rs_shr"
            lines.append(pad + "%s = %s(%s, %s)"
                         % (place, fn, place, rhs_code))
            return lines
        if base_op in ("&", "|", "^") and ty == "bool":
            joiner = {"&": "&&", "|": "||", "^": "!="}[base_op]
            lines.append(pad + "%s = (%s %s %s)"
                         % (place, place, joiner, rhs_code))
            return lines
        lines.append(pad + "%s %s %s" % (place, op, rhs_code))
        return lines

    def emit_entry_assign(self, e, inner, env, indent):
        pad = "    " * indent
        entry = inner["obj"]
        if e["op"] not in ("=", "+="):
            self.diag(e["line"], "unsupported",
                      "entry assignment operator %s is not "
                      "converted" % e["op"])
        outer = self.hoist
        self.hoist = []
        self.indent = indent
        # Rust order: RHS, then entry key, then the
        # or_insert default (evaluated eagerly).
        rhs_code, _ = self.emit_expr(e["rhs"], env)
        rhs_code = self.temp_if_needed(rhs_code)
        placed = self.try_place(entry["obj"], env)
        if placed is None:
            self.diag(e["line"], "unsupported",
                      "entry API only converts on a HashMap "
                      "place")
        map_code, map_ty, _ = placed
        if map_ty != "map[string]int":
            self.diag(e["line"], "unsupported",
                      "entry API only converts for "
                      "HashMap<String, i64>")
        key_code = self.arg_str(entry["args"][0], env)
        key_code = self.temp_if_needed(key_code)
        def_code, _ = self.emit_expr(inner["args"][0], env)
        def_code = self.temp_if_needed(def_code)
        lines = self.flush_hoist()
        self.hoist = outer
        lines.append(pad + "if !map_has(%s, %s) {"
                     % (map_code, key_code))
        lines.append(pad + "    map_set(%s, %s, %s)"
                     % (map_code, key_code, def_code))
        lines.append(pad + "}")
        if e["op"] == "=":
            lines.append(pad + "map_set(%s, %s, %s)"
                         % (map_code, key_code, rhs_code))
        else:
            lines.append(
                pad + "map_set(%s, %s, map_get(%s, %s) + %s)"
                % (map_code, key_code, map_code, key_code,
                   rhs_code))
        return lines

    def _mut_receiver_place(self, obj, code, ty):
        """Place behind a chained &mut receiver, or None
        for a temporary. c.inc().add(10): inc returns
        &mut Self, so add must write back to c itself,
        not to a copy of the intermediate value. The
        same holds for (&mut c).inc() and (*c.inc())."""
        if not self.is_place_like(code):
            return None
        if obj["kind"] == "ref":
            return code if obj["mut"] else None
        if obj["kind"] == "unary" and obj["op"] == "*":
            inner = obj["expr"]
            if inner["kind"] == "method":
                m = self.methods.get((ty, inner["name"]))
                if m is not None and m["ret"] == "&mutself":
                    return code
            if inner["kind"] == "ref" and inner["mut"]:
                return code
            return None
        if obj["kind"] == "method":
            m = self.methods.get((ty, obj["name"]))
            if m is not None and m["ret"] == "&mutself":
                return code
            if m is not None and m["ret"] == "&self":
                self.diag(obj["line"], "unsupported",
                          "mutating through a &Self reference "
                          "is not converted")
        return None

    def _returns_mut_ref(self, e, ty):
        """True if e's value is a &mut Self reference (or
        a &mut place), which Ache cannot alias."""
        if e["kind"] == "ref":
            return e["mut"]
        if e["kind"] == "method":
            m = self.methods.get((ty, e["name"]))
            return m is not None and m["ret"] == "&mutself"
        if e["kind"] == "block":
            return e["tail"] is not None \
                and self._returns_mut_ref(e["tail"], ty)
        if e["kind"] in ("if", "iflet"):
            if self._returns_mut_ref(e["then"], ty):
                return True
            return e["els"] is not None \
                and self._returns_mut_ref(e["els"], ty)
        if e["kind"] == "match":
            return any(self._returns_mut_ref(arm["body"], ty)
                       for arm in e["arms"])
        return False

    def try_mut_method_stmt(self, e, env, indent):
        """&mut self method call as statement -> writeback.
        Returns lines or None if not a mut method."""
        obj = e["obj"]
        pad = "    " * indent
        outer = self.hoist
        self.hoist = []
        self.indent = indent
        placed = self.try_place(obj, env)
        if placed is not None:
            place, obj_ty, root = placed
        else:
            obj_code, obj_ty = self.emit_expr(obj, env)
            place = None
        m = self.methods.get((obj_ty, e["name"])) \
            if obj_ty in self.structs or \
            obj_ty in self.enums else None
        if m is None or m["self_kind"] != "mut":
            # Not ours: roll back and let emit_expr handle it
            # (it will re-emit the receiver exactly once).
            self.hoist = outer
            return None
        if place is None:
            # Chained &mut receiver writes back to the
            # original place; a temporary receiver mutates
            # a temp and discards it, exactly like Rust.
            place = self._mut_receiver_place(obj, obj_code,
                                             obj_ty) \
                or self.temp(obj_code, mut=True)
        arg_codes = [code for code, _ in self.emit_seq(
            [(a, pty) for a, (_, pty) in
             zip(e["args"], m["params"])], env)] \
            if len(e["args"]) == len(m["params"]) else \
            self.diag(e["line"], "type-mismatch",
                      "expected %d arguments, got %d"
                      % (len(m["params"]), len(e["args"])))
        lines = self.flush_hoist()
        self.hoist = outer
        call = "%s_%s(%s%s)" % (
            obj_ty, e["name"], place,
            "".join(", " + c for c in arg_codes))
        if m["ret"] == "unit" or m["ret"] in ("&self",
                                              "&mutself"):
            lines.append(pad + "%s = %s" % (place, call))
        else:
            tmp = self.fresh()
            lines.append(pad + "let %s = %s" % (tmp, call))
            lines.append(pad + "%s = %s.self_" % (place, tmp))
        return lines

    # ---------- expressions ----------
    def num_literal(self, tok, line):
        text, suffix = tok.val
        if suffix in NARROW or suffix == "f32":
            self.diag(line, "unsupported-type",
                      "%s literals are not converted; use i64/f64"
                      % suffix)
        clean = text.replace("_", "")
        is_float = suffix == "f64" or "." in clean \
            or "e" in clean.lower().split("x")[-1] \
            and not clean.lower().startswith("0x")
        if clean.lower().startswith(("0x", "0o", "0b")):
            val = int(clean, 0)
            if val > 9223372036854775807:
                self.diag(line, "int-range",
                          "integer literal out of i64 range")
            return str(val), "int"
        if is_float:
            if "." not in clean and "e" not in clean.lower():
                clean += ".0"
            return clean, "float"
        val = int(clean)
        if val > 9223372036854775807:
            # i64::MIN written as -9223372036854775808 handled by
            # unary minus path; bare literal this big is usize/u64
            self.diag(line, "int-range",
                      "integer literal out of i64 range")
        return str(val), "int"

    def emit_expr(self, e, env, want=None):
        kind = e["kind"]
        if kind == "num":
            return self.num_literal(
                Tok("num", (e["text"], e["suffix"]), e["line"]),
                e["line"])
        if kind == "str":
            return ache_str(e["value"]), "string"
        if kind == "char":
            # char has no Ache equivalent; converting it to
            # its codepoint would print/compare wrong. It is
            # only accepted where a one-char string is meant
            # (push/split/contains arguments, patterns).
            self.diag(e["line"], "unsupported-type",
                      "char values are not converted; use a "
                      "one-character string or a byte literal")
        if kind == "byte":
            return str(e["value"]), "int"
        if kind == "bool":
            return ("true" if e["value"] else "false"), "bool"
        if kind == "unit":
            return "", "unit"
        if kind == "tuple":
            self.diag(e["line"], "unsupported-type",
                      "tuple values are not converted; declare "
                      "a struct")
        if kind == "path":
            return self.emit_path(e, env)
        if kind == "ref":
            inner = e["expr"]
            if inner["kind"] == "sliceidx":
                return self.emit_slice(inner, env)
            code, ty = self.emit_expr(inner, env)
            return code, ty
        if kind == "sliceidx":
            return self.emit_slice(e, env)
        if kind == "unary":
            return self.emit_unary(e, env)
        if kind == "bin":
            return self.emit_bin(e, env)
        if kind == "cast":
            return self.emit_cast(e, env)
        if kind == "call":
            return self.emit_call(e, env, want=want)
        if kind == "method":
            return self.emit_method(e, env, want=want)
        if kind == "field":
            code, ty = self.emit_expr(e["obj"], env)
            if ty in self.structs:
                fields = dict(self.structs[ty])
                if e["name"] not in fields:
                    self.diag(e["line"], "unknown-field",
                              "struct %s has no field %s"
                              % (ty, e["name"]))
                return "%s.%s" % (code, e["name"]), \
                    fields[e["name"]]
            self.diag(e["line"], "type-mismatch",
                      "field access on non-struct %s" % ty)
        if kind == "index":
            code, ty = self.emit_expr(e["obj"], env)
            code = self.temp_if_needed(code, mut=True)
            self._allow_usize_arith(e["idx"])
            idx, _ = self.emit_expr(e["idx"], env)
            idx = self.temp_if_needed(idx)
            if (ty.startswith("vec[") or ty.startswith("slice[")):
                self.panic_guard(
                    "%s >= 0 && %s < len(%s)" % (idx, idx, code),
                    "index out of bounds")
                return "%s[%s]" % (code, idx), ty[4:-1]
            if ty == "map[string]int":
                self.panic_guard(
                    "map_has(%s, %s)" % (code, idx),
                    "no entry found for key")
                return "map_get(%s, %s)" % (code, idx), "int"
            if ty == "string":
                self.diag(e["line"], "unsupported",
                          "string indexing is not converted; "
                          "use bytes() or a slice")
            self.diag(e["line"], "type-mismatch",
                      "indexing non-container %s" % ty)
        if kind == "structlit":
            return self.emit_structlit(e, env)
        if kind == "arraylit":
            return self.emit_arraylit(e["elems"], env, want,
                                      e["line"])
        if kind == "arrayrepeat":
            return self.emit_vec_repeat(e["elem"], e["count"],
                                        env, want, e["line"])
        if kind == "macro":
            return self.emit_macro(e, env, want=want)
        if kind in ("if", "match", "block", "loop", "iflet"):
            ty = want or self.infer_type(e, env)
            if ty is None or ty == "unit":
                self.diag(e["line"], "ambiguous-type",
                          "cannot infer the type of this "
                          "expression; add a type annotation")
            tmp = self.fresh()
            self.hoist_line(self.indent,
                            "let mut %s = %s"
                            % (tmp, self.zero_code(ty, e["line"])))
            if ty == "vec[int]":
                self.hoist_line(self.indent,
                                "truncate(%s, 0)" % tmp)
            for ln in self.emit_to_dest(e, tmp, env, self.indent):
                self.hoist.append(ln)
            return tmp, ty
        if kind == "assign":
            self.diag(e["line"], "unsupported",
                      "assignment as a value is not converted")
        if kind == "range":
            self.diag(e["line"], "unsupported",
                      "range values are not converted; use them "
                      "directly in a for loop")
        self.diag(e["line"], "unsupported",
                  "expression %s is not converted" % kind)

    def emit_slice(self, e, env):
        code, ty = self.emit_expr(e["obj"], env)
        if ty != "string":
            self.diag(e["line"], "container-boundary",
                      "slice values are not converted; keep "
                      "containers inside one function")
        if e["hi"] is None:
            code = self.temp_if_needed(code)
        lo = "0"
        if e["lo"] is not None:
            self._allow_usize_arith(e["lo"])
            lo, _ = self.emit_expr(e["lo"], env)
        if e["hi"] is not None:
            self._allow_usize_arith(e["hi"])
            hi, _ = self.emit_expr(e["hi"], env)
            if e["inclusive"]:
                hi = "(%s + 1)" % hi
        else:
            hi = "len(%s)" % code
        self.helper("rs_slice")
        return "rs_slice(%s, %s, %s)" % (code, lo, hi), "string"

    def emit_path(self, e, env):
        parts = e["parts"]
        if len(parts) == 1:
            nm = parts[0]
            if nm in env:
                return env[nm][1], env[nm][0]
            if nm in self.consts:
                return nm, self.consts[nm]
            if nm == "None":
                self.diag(e["line"], "unsupported-type",
                          "Option values are not converted")
            self.diag(e["line"], "unknown-name",
                      "undefined name %s" % nm)
        # associated consts / enum unit variant / Self
        if parts == ["i64", "MAX"]:
            return "9223372036854775807", "int"
        if parts == ["i64", "MIN"]:
            return "(0 - 9223372036854775807 - 1)", "int"
        if parts == ["f64", "INFINITY"]:
            return "(1.0 / 0.0)", "float"
        if parts == ["f64", "NEG_INFINITY"]:
            return "(-1.0 / 0.0)", "float"
        if parts == ["f64", "NAN"]:
            return "(0.0 / 0.0)", "float"
        if parts == ["f64", "consts", "PI"] or parts[-1] == "PI" \
                and "consts" in parts:
            return "3.141592653589793", "float"
        if parts[-1] == "E" and "consts" in parts:
            return "2.718281828459045", "float"
        if parts[0] == "Self" and self.cur_self:
            parts = [self.cur_self[0]] + parts[1:]
        if len(parts) == 2:
            type_name, member = parts
            if type_name in self.enums:
                variants = dict(self.enums[type_name])
                if member in variants:
                    if variants[member] is not None:
                        self.diag(e["line"], "type-mismatch",
                                  "variant %s needs a payload"
                                  % member)
                    return "%s.%s" % (type_name, member), type_name
            assoc_const = "%s_%s" % (type_name, member)
            if assoc_const in self.consts:
                return assoc_const, self.consts[assoc_const]
            if self.struct_kind.get(type_name) == "unit" \
                    and member == type_name:
                return "%s()" % type_name, type_name
        if self.struct_kind.get(parts[-1]) == "unit" \
                and len(parts) == 1:
            return "%s()" % parts[-1], parts[-1]
        self.diag(e["line"], "unknown-name",
                  "undefined path %s" % "::".join(parts))

    def emit_unary(self, e, env):
        op = e["op"]
        if op == "*":
            # deref of simple place/value: identity
            return self.emit_expr(e["expr"], env)
        if op in ("-", "!") and id(e) not in \
                self.usize_arith_ok \
                and self._is_usize_expr(e["expr"], env):
            self.diag(e["line"], "unsupported",
                      "usize arithmetic is not converted "
                      "(underflow/overflow past int64); "
                      "cast to i64 first")
        code, ty = self.emit_expr(e["expr"], env)
        if op == "-":
            if ty == "int":
                # -9223372036854775808 literal special: num
                # literal already range-checked; wrapping neg
                # is native in Ache
                return "(-%s)" % code, "int"
            if ty == "float":
                return "(-%s)" % code, "float"
            self.diag(e["line"], "type-mismatch",
                      "negating %s" % ty)
        if op == "!":
            if ty == "bool":
                return "(!%s)" % code, "bool"
            if ty == "int":
                return "(~%s)" % code, "int"
            self.diag(e["line"], "type-mismatch",
                      "! on %s" % ty)
        self.diag(e["line"], "unsupported",
                  "unary %s is not converted" % op)

    def emit_bin(self, e, env):
        op = e["op"]
        if op in ("&&", "||"):
            outer = self.hoist
            self.hoist = []
            lc, lt = self.emit_expr(e["left"], env)
            left_hoist = self.hoist
            self.hoist = []
            rc, rt = self.emit_expr(e["right"], env)
            right_hoist = self.hoist
            self.hoist = outer
            if lt != "bool" or rt != "bool":
                self.diag(e["line"], "type-mismatch",
                          "%s needs bool operands" % op)
            self.hoist += left_hoist
            if not right_hoist:
                # Ache && / || short-circuit the same way.
                return "(%s %s %s)" % (lc, op, rc), "bool"
            # The RHS hoisted lines must run only when Rust
            # would evaluate the RHS.
            lc = self.temp_if_needed(lc)
            tmp = self.fresh()
            self.hoist_line(self.indent, "let mut %s = %s"
                            % (tmp, "false" if op == "&&"
                               else "true"))
            cond = lc if op == "&&" else "!(%s)" % lc
            self.hoist_line(self.indent, "if %s {" % cond)
            for ln in right_hoist:
                self.hoist.append("    " + ln)
            self.hoist_line(self.indent + 1,
                            "%s = %s" % (tmp, rc))
            self.hoist_line(self.indent, "}")
            return tmp, "bool"
        (lc, lt), (rc, rt) = self.emit_seq(
            [(e["left"], None), (e["right"], None)], env)
        if op in ("&", "|", "^") and lt == "bool" and rt == "bool":
            joiner = {"&": "&&", "|": "||", "^": "!="}[op]
            # eager: hoist both sides already evaluated in
            # order by hoist mechanism for calls; plain exprs
            # in Ache && would short-circuit, so temp them
            lt_tmp = self.fresh()
            rt_tmp = self.fresh()
            self.hoist_line(self.indent,
                            "let %s = %s" % (lt_tmp, lc))
            self.hoist_line(self.indent,
                            "let %s = %s" % (rt_tmp, rc))
            return "(%s %s %s)" % (lt_tmp, joiner, rt_tmp), "bool"
        if op in ("==", "!="):
            if lt != rt:
                self.diag(e["line"], "type-mismatch",
                          "comparing %s with %s" % (lt, rt))
            if (lt.startswith("vec[") or lt.startswith("slice[")) or lt == "map[string]int":
                self.diag(e["line"], "unsupported",
                          "container equality is not converted")
            if lt in self.structs:
                if lt not in self.derive_eq:
                    self.diag(e["line"], "unsupported",
                              "struct equality needs "
                              "#[derive(PartialEq)]")
                # fieldwise; operands may be effectful: temp
                a = self.fresh()
                b = self.fresh()
                self.hoist_line(self.indent, "let %s = %s"
                                % (a, lc))
                self.hoist_line(self.indent, "let %s = %s"
                                % (b, rc))
                parts = []
                for fname, fty in self.structs[lt]:
                    if fty in self.structs or fty in self.enums:
                        self.diag(e["line"], "unsupported",
                                  "nested struct equality is not "
                                  "converted")
                    parts.append("(%s.%s == %s.%s)"
                                 % (a, fname, b, fname))
                joined = " && ".join(parts) if parts else "true"
                if op == "!=":
                    joined = "(!(%s))" % joined
                return "(%s)" % joined, "bool"
            if lt in self.enums and lt not in self.derive_eq:
                self.diag(e["line"], "unsupported",
                          "enum equality needs "
                          "#[derive(PartialEq)]")
            return "(%s %s %s)" % (lc, op, rc), "bool"
        if op in ("<", "<=", ">", ">="):
            if lt == "string" and rt == "string":
                self.helper("rs_strcmp")
                cmp_op = {"<": "< 0", "<=": "<= 0", ">": "> 0",
                          ">=": ">= 0"}[op]
                return "(rs_strcmp(%s, %s) %s)" % (lc, rc, cmp_op), \
                    "bool"
            if lt not in ("int", "float") or rt not in ("int",
                                                        "float"):
                self.diag(e["line"], "type-mismatch",
                          "ordering %s and %s" % (lt, rt))
            return "(%s %s %s)" % (lc, op, rc), "bool"
        if op == "+" and lt == "string" and rt == "string":
            return "(%s + %s)" % (lc, rc), "string"
        if lt == "int" and rt == "int":
            if op in ("+", "-", "*", "/", "%", "<<", ">>",
                      "&", "|", "^") and \
                    id(e) not in self.usize_arith_ok and \
                    any(self._is_usize_expr(side, env)
                        for side in (e["left"], e["right"])):
                self.diag(e["line"], "unsupported",
                          "usize arithmetic is not converted "
                          "(underflow/overflow past int64); "
                          "cast to i64 first")
            if op == "/":
                self.helper("rs_div")
                return "rs_div(%s, %s)" % (lc, rc), "int"
            if op == "%":
                self.helper("rs_rem")
                return "rs_rem(%s, %s)" % (lc, rc), "int"
            if op in ("<<", ">>"):
                self.helper("rs_shl")
                fn = "rs_shl" if op == "<<" else "rs_shr"
                return "%s(%s, %s)" % (fn, lc, rc), "int"
            if op in ("+", "-", "*", "&", "|", "^"):
                return "(%s %s %s)" % (lc, op, rc), "int"
        if lt == "float" and rt == "float":
            if op == "%":
                self.diag(e["line"], "unsupported",
                          "float remainder is not converted")
            if op in ("+", "-", "*", "/"):
                return "(%s %s %s)" % (lc, op, rc), "float"
        self.diag(e["line"], "type-mismatch",
                  "operator %s on %s and %s is not converted"
                  % (op, lt, rt))

    def emit_cast(self, e, env):
        ty = e["ty"]
        if e["expr"]["kind"] == "char":
            if ty[0] == "named" and ty[1] in (["i64"],
                                              ["usize"],
                                              ["isize"]):
                v = e["expr"]["value"]
                if len(v) != 1:
                    self.diag(e["line"], "syntax",
                              "bad char literal")
                return str(ord(v)), "int"
            self.diag(e["line"], "unsupported-type",
                      "char cast is not converted")
        code, from_ty = self.emit_expr(e["expr"], env)
        if ty[0] == "named" and ty[1] == ["usize"]:
            if from_ty == "int":
                self.helper("rs_usize")
                return "rs_usize(%s)" % code, "int"
            self.diag(e["line"], "unsupported",
                      "cast to usize is not converted")
        to_ty = self.resolve_type(ty, boundary=False)
        if from_ty == to_ty:
            return code, to_ty
        if from_ty == "int" and to_ty == "float":
            return "(%s * 1.0)" % code, "float"
        if from_ty == "float" and to_ty == "int":
            self.helper("rs_f64_to_i64")
            return "rs_f64_to_i64(%s)" % code, "int"
        if from_ty == "bool" and to_ty == "int":
            tmp = self.fresh()
            self.hoist_line(self.indent, "let mut %s = 0" % tmp)
            self.hoist_line(self.indent,
                            "if %s { %s = 1 }" % (code, tmp))
            return tmp, "int"
        self.diag(e["line"], "unsupported",
                  "cast from %s to %s is not converted"
                  % (from_ty, to_ty))

    def emit_arraylit(self, elems, env, want, line):
        if not elems:
            if want is not None and (want.startswith("vec[") or want.startswith("slice[")):
                if want == "vec[string]":
                    return 'split("", ",")', want
                tmp = self.fresh()
                self.hoist_line(self.indent,
                                "let mut %s = [0]" % tmp)
                self.hoist_line(self.indent,
                                "truncate(%s, 0)" % tmp)
                return tmp, want
            self.diag(line, "ambiguous-type",
                      "empty Vec needs a type annotation")
        codes = []
        elem_ty = None
        for code, ty in self.emit_seq(
                [(el, None) for el in elems], env):
            if elem_ty is None:
                elem_ty = ty
            elif ty != elem_ty:
                self.diag(line, "type-mismatch",
                          "mixed element types in Vec literal")
            codes.append(code)
        if elem_ty not in ("int", "string"):
            self.diag(line, "unsupported-type",
                      "Vec of %s is not converted; Ache arrays "
                      "hold int or string" % elem_ty)
        return "[%s]" % ", ".join(codes), "vec[%s]" % elem_ty

    def emit_vec_repeat(self, elem, count, env, want, line):
        # The element is evaluated once, then the count.
        code, ty = self.emit_expr(elem, env)
        code = self.temp_if_needed(code)
        self._allow_usize_arith(count)
        cnt, _ = self.emit_expr(count, env)
        cnt = self.temp_if_needed(cnt)
        if ty not in ("int", "string"):
            self.diag(line, "unsupported-type",
                      "Vec of %s is not converted" % ty)
        self.panic_guard(
            "%s >= 0 && %s <= %d" % (
                cnt, cnt,
                1152921504606846975 if ty == "int"
                else 384307168202282325),
            "capacity overflow")
        tmp = self.fresh()
        seed = "[0]" if ty == "int" else '[""]'
        self.hoist_line(self.indent, "let mut %s = %s"
                        % (tmp, seed))
        self.hoist_line(self.indent, "truncate(%s, 0)" % tmp)
        idx = self.fresh()
        self.hoist_line(self.indent,
                        "for %s in 0..%s {" % (idx, cnt))
        self.hoist_line(self.indent + 1,
                        "push(%s, %s)" % (tmp, code))
        self.hoist_line(self.indent, "}")
        return tmp, "vec[%s]" % ty

    def emit_structlit(self, e, env):
        parts = e["parts"]
        if parts[0] == "Self" and self.cur_self:
            parts = [self.cur_self[0]] + parts[1:]
        name = parts[-1]
        if name not in self.structs:
            self.diag(e["line"], "unknown-type",
                      "unknown struct %s" % name)
        fields = self.structs[name]
        given = {}
        for fname, val, fline in e["fields"]:
            if fname in given:
                self.diag(fline, "syntax",
                          "duplicate field %s" % fname)
            given[fname] = val
        for fname in given:
            if fname not in dict(fields):
                self.diag(e["line"], "unknown-field",
                          "struct %s has no field %s"
                          % (name, fname))
        # Fields evaluate in source order, the update base
        # last; the base is temped so it evaluates once.
        field_ty = dict(fields)
        given_codes = {}
        seq = self.emit_seq(
            [(val, field_ty[fname])
             for fname, val, _ in e["fields"]], env)
        for (fname, val, _), (code, ty) in zip(e["fields"],
                                               seq):
            code = self.coerce(code, ty, field_ty[fname],
                               e["line"])
            if e["base"] is not None:
                # The base hoists after the fields; field
                # values must be evaluated before it.
                code = self.temp_if_needed(code)
            given_codes[fname] = code
        base_code = None
        if e["base"] is not None:
            base = e["base"]
            if base["kind"] == "call" and base["fn"]["kind"] \
                    == "path" and base["fn"]["parts"][-1] \
                    == "default":
                base_code = None
            else:
                base_code, base_ty = self.emit_expr(base, env)
                if base_ty != name:
                    self.diag(e["line"], "type-mismatch",
                              "struct update base must be %s"
                              % name)
                base_code = self.temp_if_needed(base_code)
        codes = []
        for fname, fty in fields:
            if fname in given_codes:
                codes.append(given_codes[fname])
            elif base_code is not None:
                codes.append("%s.%s" % (base_code, fname))
            elif e["base"] is not None:
                codes.append(self.zero_code(fty, e["line"]))
            else:
                self.diag(e["line"], "syntax",
                          "missing field %s in %s literal"
                          % (fname, name))
        return "%s(%s)" % (name, ", ".join(codes)), name

    def emit_call(self, e, env, want=None):
        fn = e["fn"]
        if fn["kind"] == "path":
            parts = fn["parts"]
            if parts[0] == "Self" and self.cur_self:
                parts = [self.cur_self[0]] + parts[1:]
            if len(parts) == 1:
                name = parts[0]
                if name in self.funcs:
                    params, ret = self.funcs[name]
                    codes = self.emit_args(e["args"], params, env,
                                           e["line"])
                    return "%s(%s)" % (name, ", ".join(codes)), ret
                if name in self.structs:
                    # tuple struct construction
                    fields = self.structs[name]
                    if len(e["args"]) != len(fields):
                        self.diag(e["line"], "type-mismatch",
                                  "%s takes %d fields"
                                  % (name, len(fields)))
                    codes = []
                    seq = self.emit_seq(
                        [(a, fty) for a, (_, fty) in
                         zip(e["args"], fields)], env)
                    for (code, ty), (_, fty) in zip(seq,
                                                    fields):
                        codes.append(self.coerce(code, ty, fty,
                                                 e["line"]))
                    return "%s(%s)" % (name, ", ".join(codes)), name
                if name in ("Some", "Ok", "Err"):
                    self.diag(e["line"], "unsupported-type",
                              "Option/Result values are not "
                              "converted")
                self.diag(e["line"], "unknown-call",
                          "unknown function %s" % name)
            if len(parts) == 2:
                type_name, member = parts
                if type_name in self.enums:
                    variants = dict(self.enums[type_name])
                    if member not in variants:
                        self.diag(e["line"], "unknown-name",
                                  "unknown variant %s" % member)
                    payload = variants[member]
                    if payload is None:
                        self.diag(e["line"], "type-mismatch",
                                  "variant %s takes no payload"
                                  % member)
                    if len(e["args"]) != 1:
                        self.diag(e["line"], "type-mismatch",
                                  "variant %s takes one payload"
                                  % member)
                    code, ty = self.emit_expr(e["args"][0], env,
                                              want=payload)
                    code = self.coerce(code, ty, payload,
                                       e["line"])
                    return "%s.%s(%s)" % (type_name, member,
                                           code), type_name
                m = self.methods.get((type_name, member))
                if m is not None:
                    if m["self_kind"] is not None:
                        self.diag(e["line"], "unsupported",
                                  "UFCS method calls are not "
                                  "converted; use obj.%s()" % member)
                    codes = self.emit_args(e["args"], m["params"],
                                           env, e["line"])
                    ret = m["ret"]
                    if ret in ("&self", "&mutself"):
                        ret = type_name
                    return "%s_%s(%s)" % (type_name, member,
                                           ", ".join(codes)), ret
                if type_name == "String" and member == "new":
                    return '""', "string"
                if type_name == "String" and \
                        member == "with_capacity":
                    self.capacity_arg(e, env,
                                      1152921504606846975)
                    return '""', "string"
                if type_name == "String" and member == "from":
                    if e["args"][0]["kind"] == "char":
                        return ache_str(
                            e["args"][0]["value"]), "string"
                    code, ty = self.emit_expr(e["args"][0], env)
                    if ty != "string":
                        self.diag(e["line"], "type-mismatch",
                                  "String::from needs a string")
                    return code, "string"
                if type_name == "Vec" and member == "new":
                    if want is not None \
                            and (want.startswith("vec[") or want.startswith("slice[")):
                        return self.emit_arraylit([], env, want,
                                                  e["line"])
                    self.diag(e["line"], "ambiguous-type",
                              "Vec::new needs a type annotation")
                if type_name == "Vec" and member == "with_capacity":
                    if want is not None \
                            and (want.startswith("vec[") or
                                 want.startswith("slice[")):
                        # Vec<T> panics past isize::MAX /
                        # size_of::<T>() elements.
                        self.capacity_arg(
                            e, env,
                            1152921504606846975
                            if want in ("vec[int]", "slice[int]")
                            else 384307168202282325)
                        return self.emit_arraylit([], env, want,
                                                  e["line"])
                    self.diag(e["line"], "ambiguous-type",
                              "Vec::with_capacity needs a type "
                              "annotation")
                if type_name == "HashMap" and member in (
                        "new", "with_capacity"):
                    if member == "with_capacity":
                        self.capacity_arg(e, env,
                                          144115188075855872)
                    return "map_new()", "map[string]int"
                if type_name in self.structs \
                        and member == "default":
                    return self.zero_code(type_name, e["line"]), \
                        type_name
            if parts[-2:] == ["cmp", "min"] or parts == ["min"]:
                (a, _), (b, _) = self.emit_seq(
                    [(e["args"][0], None),
                     (e["args"][1], None)], env)
                return "min(%s, %s)" % (a, b), "int"
            if parts[-2:] == ["cmp", "max"] or parts == ["max"]:
                (a, _), (b, _) = self.emit_seq(
                    [(e["args"][0], None),
                     (e["args"][1], None)], env)
                return "max(%s, %s)" % (a, b), "int"
            self.diag(e["line"], "unknown-call",
                      "unknown function %s" % "::".join(parts))
        self.diag(e["line"], "unsupported",
                  "calling a non-function value is not converted")

    def capacity_arg(self, e, env, limit):
        """with_capacity(n): n is evaluated even though the
        capacity itself is not modelled. A negative usize
        cast panics in Rust, and a huge capacity panics
        with capacity overflow (or aborts on allocation
        failure) instead of returning an empty container,
        so both ends are guarded."""
        self._allow_usize_arith(e["args"][0])
        code, _ = self.emit_expr(e["args"][0], env)
        code = self.temp_if_needed(code)
        self.panic_guard("%s >= 0 && %s <= %d"
                         % (code, code, limit),
                         "capacity overflow")

    def emit_args(self, args, params, env, line):
        if len(args) != len(params):
            self.diag(line, "type-mismatch",
                      "expected %d arguments, got %d"
                      % (len(params), len(args)))
        codes = []
        seq = self.emit_seq(
            [(a, pty) for a, (_, pty) in zip(args, params)],
            env)
        for (code, ty), (_, pty) in zip(seq, params):
            codes.append(self.coerce(code, ty, pty, line))
        return codes

    def emit_method(self, e, env, want=None):
        name = e["name"]
        obj = e["obj"]
        # iterator idioms first (obj is method chain)
        handled = self.try_iter_idiom(e, env, want)
        if handled is not None:
            return handled
        if obj["kind"] == "char" and name == "to_string":
            return ache_str(obj["value"]), "string"
        # A place receiver is evaluated once, through
        # place_code (index temp + bounds guard); mutating
        # handlers reuse that place instead of re-emitting.
        placed = self.try_place(obj, env)
        if placed is not None:
            code, ty, _ = placed
            e["_place"] = code
        else:
            code, ty = self.emit_expr(obj, env)
            e.pop("_place", None)
        args = e["args"]
        # struct/enum methods
        if ty in self.structs or ty in self.enums:
            m = self.methods.get((ty, name))
            if m is None:
                if name == "clone":
                    return code, ty
                self.diag(e["line"], "unknown-call",
                          "method %s is not converted" % name)
            if m["self_kind"] == "mut":
                # value position: writeback to the place
                # (including a chained &mut receiver's
                # original place), or to a temp for a
                # temporary receiver
                place = e.get("_place") or \
                    self._mut_receiver_place(obj, code, ty) \
                    or self.temp(code, mut=True)
                arg_codes = self.emit_args(args, m["params"], env,
                                           e["line"])
                call = "%s_%s(%s%s)" % (
                    ty, name, place,
                    "".join(", " + c for c in arg_codes))
                if m["ret"] in ("&self", "&mutself"):
                    self.hoist_line(self.indent,
                                    "%s = %s" % (place, call))
                    return place, ty
                if m["ret"] == "unit":
                    self.hoist_line(self.indent,
                                    "%s = %s" % (place, call))
                    return "", "unit"
                tmp = self.fresh()
                self.hoist_line(self.indent,
                                "let %s = %s" % (tmp, call))
                self.hoist_line(self.indent,
                                "%s = %s.self_" % (place, tmp))
                return "%s.value" % tmp, m["ret"]
            arg_codes = self.emit_args(args, m["params"], env,
                                       e["line"])
            ret = m["ret"]
            if ret in ("&self", "&mutself"):
                ret = ty
            return "%s_%s(%s%s)" % (
                ty, name, code,
                "".join(", " + c for c in arg_codes)), ret
        if ty == "string":
            return self.string_method(e, code, env)
        if (ty.startswith("vec[") or ty.startswith("slice[")):
            return self.vec_method(e, code, ty, env)
        if ty == "map[string]int":
            return self.map_method(e, code, env)
        if ty in ("int", "float", "bool"):
            if ty == "int" and name not in (
                    "clone", "to_string", "min", "max") \
                    and self._is_usize_expr(obj, env):
                self.diag(e["line"], "unsupported",
                          "usize method %s is not converted; "
                          "cast to i64 first" % name)
            return self.num_method(e, code, ty, env)
        self.diag(e["line"], "unknown-call",
                  "method %s on %s is not converted" % (name, ty))

    def method_place(self, e, code, env):
        place = e.get("_place")
        if place is not None:
            return place
        return self.temp(code, mut=True)

    def split_build(self, s_code, sep_code):
        """Hoist construction of a vec[string] for
        split(sep) (sep_code given) or split_whitespace
        (sep_code None), with exact Rust semantics: empty
        separator yields ["", chars..., ""], empty input
        split by a separator yields [""], whitespace runs
        yield no empty pieces. Arrays cannot cross Ache
        function boundaries, so this is inline."""
        self.helper("rs_utf8")
        ind = self.indent
        s_tmp = self.temp_if_needed(s_code)
        out = self.fresh()
        self.hoist_line(ind, "let mut %s = [\"\"]" % out)
        self.hoist_line(ind, "truncate(%s, 0)" % out)
        if sep_code is None:
            i = self.fresh()
            start = self.fresh()
            d = self.fresh()
            self.hoist_line(ind, "let mut %s = 0" % i)
            self.hoist_line(ind, "let mut %s = 0 - 1" % start)
            self.hoist_line(ind, "while %s < len(%s) {"
                            % (i, s_tmp))
            self.hoist_line(ind + 1, "let %s = rs_decode(%s, %s)"
                            % (d, s_tmp, i))
            self.hoist_line(ind + 1, "if rs_is_ws(%s / 8) {" % d)
            self.hoist_line(
                ind + 2,
                "if %s >= 0 { push(%s, slice(%s, %s, %s)); "
                "%s = 0 - 1 }" % (start, out, s_tmp, start, i,
                                   start))
            self.hoist_line(ind + 1, "} else if %s < 0 { %s = %s }"
                            % (start, start, i))
            self.hoist_line(ind + 1, "%s += %s %% 8" % (i, d))
            self.hoist_line(ind, "}")
            self.hoist_line(
                ind, "if %s >= 0 { push(%s, slice(%s, %s, "
                "len(%s))) }" % (start, out, s_tmp, start, s_tmp))
            return out
        sep_tmp = self.temp_if_needed(sep_code)
        i = self.fresh()
        d = self.fresh()
        rest = self.fresh()
        at = self.fresh()
        searching = self.fresh()
        self.hoist_line(ind, "if %s == \"\" {" % sep_tmp)
        self.hoist_line(ind + 1, "push(%s, \"\")" % out)
        self.hoist_line(ind + 1, "let mut %s = 0" % i)
        self.hoist_line(ind + 1, "while %s < len(%s) {"
                        % (i, s_tmp))
        self.hoist_line(ind + 2, "let %s = rs_decode(%s, %s)"
                        % (d, s_tmp, i))
        self.hoist_line(ind + 2,
                        "push(%s, slice(%s, %s, %s + %s %% 8))"
                        % (out, s_tmp, i, i, d))
        self.hoist_line(ind + 2, "%s += %s %% 8" % (i, d))
        self.hoist_line(ind + 1, "}")
        self.hoist_line(ind + 1, "push(%s, \"\")" % out)
        self.hoist_line(ind, "} else {")
        self.hoist_line(ind + 1, "let mut %s = %s" % (rest, s_tmp))
        self.hoist_line(ind + 1, "let mut %s = true" % searching)
        self.hoist_line(ind + 1, "while %s {" % searching)
        self.hoist_line(ind + 2, "let %s = index_of(%s, %s)"
                        % (at, rest, sep_tmp))
        self.hoist_line(ind + 2, "if %s < 0 {" % at)
        self.hoist_line(ind + 3, "push(%s, %s)" % (out, rest))
        self.hoist_line(ind + 3, "%s = false" % searching)
        self.hoist_line(ind + 2, "} else {")
        self.hoist_line(ind + 3, "push(%s, slice(%s, 0, %s))"
                        % (out, rest, at))
        self.hoist_line(
            ind + 3, "%s = slice(%s, %s + len(%s), len(%s))"
            % (rest, rest, at, sep_tmp, rest))
        self.hoist_line(ind + 2, "}")
        self.hoist_line(ind + 1, "}")
        self.hoist_line(ind, "}")
        return out

    def try_iter_idiom(self, e, env, want):
        name = e["name"]
        obj = e["obj"]
        # s.split_whitespace().collect() / s.split(c).collect()
        # m.keys().cloned().collect()
        if name == "collect" and obj["kind"] == "method":
            inner = obj
            if inner["name"] == "cloned" \
                    and inner["obj"]["kind"] == "method" \
                    and inner["obj"]["name"] == "keys":
                if not self.allow_keys_collect:
                    self.diag(e["line"], "map-order",
                              "collecting HashMap keys is not "
                              "converted unless the next "
                              "statement sorts them (Rust key "
                              "order is randomized)")
                map_code, map_ty = self.emit_expr(
                    inner["obj"]["obj"], env)
                if map_ty != "map[string]int":
                    self.diag(e["line"], "unsupported",
                              "keys().cloned().collect() only "
                              "converts for HashMap<String, i64>")
                return "map_keys(%s)" % map_code, "vec[string]"
            if inner["name"] in ("split_whitespace", "split"):
                s_code, s_ty = self.emit_expr(inner["obj"], env)
                if s_ty != "string":
                    self.diag(e["line"], "type-mismatch",
                              "split needs a string")
                if inner["name"] == "split_whitespace":
                    return self.split_build(s_code, None), \
                        "vec[string]"
                sep_code = self.arg_str(inner["args"][0], env)
                return self.split_build(s_code, sep_code), \
                    "vec[string]"
            self.diag(e["line"], "unsupported",
                      "iterator collect is not converted except "
                      "split/keys idioms; write an explicit "
                      "for loop")
        # s.split_whitespace().next().unwrap_or("")
        if name == "unwrap_or" and obj["kind"] == "method" \
                and obj["name"] == "next" \
                and obj["obj"]["kind"] == "method" \
                and obj["obj"]["name"] == "split_whitespace":
            s_code, _ = self.emit_expr(obj["obj"]["obj"], env)
            parts = self.split_build(s_code, None)
            def_code, _ = self.emit_expr(e["args"][0], env)
            tmp = self.fresh()
            self.hoist_line(self.indent,
                            "let mut %s = %s" % (tmp, def_code))
            self.hoist_line(self.indent,
                            "if len(%s) > 0 { %s = %s[0] }"
                            % (parts, tmp, parts))
            return tmp, "string"
        # map.get(k).copied().unwrap_or(d) / vec.get(i)...
        if name in ("unwrap_or", "unwrap", "is_some", "is_none",
                    "expect") and obj["kind"] == "method" \
                and obj["name"] in ("copied", "cloned"):
            inner = obj["obj"]
            if inner["kind"] == "method" \
                    and inner["name"] in ("get", "first",
                                          "last", "pop"):
                return self.option_get(e, inner, env)
        if name in ("unwrap_or", "unwrap", "is_some", "is_none",
                    "expect") and obj["kind"] == "method" \
                and obj["name"] in ("get", "pop", "first",
                                    "last"):
            return self.option_get(e, obj, env)
        if name in ("map", "filter", "fold", "any", "all", "find",
                    "sum", "product", "count", "enumerate", "zip",
                    "chain", "skip", "take", "flat_map"):
            self.diag(e["line"], "unsupported",
                      "iterator adapters are not converted; "
                      "write an explicit for loop")
        return None

    def option_get(self, e, get_node, env):
        name = e["name"]
        placed = self.try_place(get_node["obj"], env)
        if placed is not None:
            obj_code, obj_ty, _ = placed
        else:
            obj_code, obj_ty = self.emit_expr(get_node["obj"],
                                              env)
            obj_code = self.temp_if_needed(obj_code, mut=True)
        if get_node["name"] == "pop":
            if not (obj_ty.startswith("vec[") or obj_ty.startswith("slice[")) \
                    or self._array_tag(get_node["obj"], env) \
                    or self._ref_array_tag(get_node["obj"], env):
                self.diag(e["line"], "unsupported",
                          "pop().%s only converts for Vec" % name)
            elem = obj_ty[4:-1]
            if name in ("unwrap", "expect"):
                if name == "expect":
                    msg, _ = self.emit_expr(e["args"][0], env)
                    msg = self.temp_if_needed(msg)
                    self.panic_guard_code(
                        "len(%s) > 0" % obj_code, msg)
                else:
                    self.panic_guard(
                        "len(%s) > 0" % obj_code,
                        "called `Option::unwrap()` on a "
                        "`None` value")
                return "pop(%s)" % obj_code, elem
            if name == "unwrap_or":
                def_code, _ = self.emit_expr(e["args"][0], env)
                tmp = self.fresh()
                self.hoist_line(self.indent, "let mut %s = %s"
                                % (tmp, def_code))
                self.hoist_line(
                    self.indent,
                    "if len(%s) > 0 { %s = pop(%s) }"
                    % (obj_code, tmp, obj_code))
                return tmp, elem
            if name in ("is_some", "is_none"):
                # pop() consumes the element either way.
                tmp = self.fresh()
                dropped = self.fresh()
                self.hoist_line(
                    self.indent, "let mut %s = %s"
                    % (tmp, "false" if name == "is_some"
                       else "true"))
                self.hoist_line(self.indent,
                                "if len(%s) > 0 {" % obj_code)
                self.hoist_line(self.indent + 1,
                                "let %s = pop(%s)"
                                % (dropped, obj_code))
                self.hoist_line(self.indent + 1, "%s = %s"
                                % (tmp, "true"
                                   if name == "is_some"
                                   else "false"))
                self.hoist_line(self.indent, "}")
                return tmp, "bool"
            self.diag(e["line"], "unsupported",
                      "Option method %s is not converted" % name)
        arg_code = None
        if get_node["args"]:
            if obj_ty == "map[string]int":
                arg_code = self.arg_str(get_node["args"][0], env)
            else:
                self._allow_usize_arith(get_node["args"][0])
                arg_code, _ = self.emit_expr(
                    get_node["args"][0], env)
            arg_code = self.temp_if_needed(arg_code)
        if obj_ty == "map[string]int":
            cond = "map_has(%s, %s)" % (obj_code, arg_code)
            val = "map_get(%s, %s)" % (obj_code, arg_code)
            val_ty = "int"
        elif (obj_ty.startswith("vec[") or obj_ty.startswith("slice[")):
            if get_node["name"] == "first":
                cond = "len(%s) > 0" % obj_code
                val = "%s[0]" % obj_code
            elif get_node["name"] == "last":
                cond = "len(%s) > 0" % obj_code
                val = "%s[len(%s) - 1]" % (obj_code, obj_code)
            else:
                cond = "(%s >= 0 && %s < len(%s))" % (
                    arg_code, arg_code, obj_code)
                val = "%s[%s]" % (obj_code, arg_code)
            val_ty = obj_ty[4:-1]
        else:
            self.diag(e["line"], "unsupported",
                      "get().%s only converts for HashMap/Vec"
                      % name)
        if name in ("unwrap", "expect"):
            if name == "expect":
                msg, _ = self.emit_expr(e["args"][0], env)
                msg = self.temp_if_needed(msg)
                self.panic_guard_code(cond, msg)
            else:
                self.panic_guard(
                    cond, "called `Option::unwrap()` on a "
                    "`None` value")
            return val, val_ty
        if name == "is_some":
            return "(%s)" % cond, "bool"
        if name == "is_none":
            return "(!%s)" % cond, "bool"
        if name == "unwrap_or":
            def_code, _ = self.emit_expr(e["args"][0], env)
            tmp = self.fresh()
            self.hoist_line(self.indent, "let mut %s = %s"
                            % (tmp, def_code))
            self.hoist_line(self.indent, "if %s { %s = %s }"
                            % (cond, tmp, val))
            return tmp, val_ty
        self.diag(e["line"], "unsupported",
                  "Option method %s is not converted" % name)

    def arg_str(self, node_arg, env):
        if node_arg["kind"] == "char":
            return ache_str(node_arg["value"])
        code, ty = self.emit_expr(node_arg, env)
        if ty != "string":
            self.diag(node_arg["line"], "type-mismatch",
                      "expected a string argument")
        return code

    def string_method(self, e, code, env):
        name = e["name"]
        args = e["args"]
        if name == "len":
            return "len(%s)" % code, "int"
        if name == "is_empty":
            return "(len(%s) == 0)" % code, "bool"
        if name == "contains":
            return "contains(%s, %s)" % (
                code, self.arg_str(args[0], env)), "bool"
        if name == "starts_with":
            return "starts_with(%s, %s)" % (
                code, self.arg_str(args[0], env)), "bool"
        if name == "ends_with":
            return "ends_with(%s, %s)" % (
                code, self.arg_str(args[0], env)), "bool"
        if name in ("trim", "trim_start", "trim_end"):
            self.helper("rs_trim")
            mode = {"trim": 0, "trim_start": 1,
                    "trim_end": 2}[name]
            return "rs_trim(%s, %d)" % (code, mode), "string"
        if name == "to_ascii_uppercase":
            return "upper(%s)" % code, "string"
        if name == "to_ascii_lowercase":
            return "lower(%s)" % code, "string"
        if name in ("to_uppercase", "to_lowercase"):
            self.helper("rs_case")
            return "rs_case(%s, %s)" % (
                code, "true" if name == "to_uppercase"
                else "false"), "string"
        if name == "replace":
            self.helper("rs_replace_n")
            old = self.arg_str(args[0], env)
            new = self.arg_str(args[1], env)
            return "rs_replace_n(%s, %s, %s, 0 - 1)" % (
                code, old, new), "string"
        if name == "replacen":
            self.helper("rs_replace_n")
            old = self.arg_str(args[0], env)
            new = self.arg_str(args[1], env)
            n_code, _ = self.emit_expr(args[2], env)
            n_code = self.temp_if_needed(n_code)
            self.panic_guard("%s >= 0" % n_code,
                             "replacen count out of range")
            return "rs_replace_n(%s, %s, %s, %s)" % (
                code, old, new, n_code), "string"
        if name == "repeat":
            n_code, _ = self.emit_expr(args[0], env)
            n_code = self.temp_if_needed(n_code)
            self.panic_guard("%s >= 0" % n_code,
                             "capacity overflow")
            return "repeat(%s, %s)" % (code, n_code), "string"
        if name in ("clone", "to_string", "to_owned", "as_str"):
            return code, "string"
        if name == "push_str":
            place = self.method_place(e, code, env)
            self.hoist_line(self.indent, "%s = %s + %s"
                            % (place, place,
                               self.arg_str(args[0], env)))
            return "", "unit"
        if name == "push":
            place = self.method_place(e, code, env)
            if args[0]["kind"] != "char":
                self.diag(e["line"], "unsupported",
                          "push(char) only converts for char "
                          "literals")
            self.hoist_line(self.indent, "%s = %s + %s"
                            % (place, place,
                               ache_str(args[0]["value"])))
            return "", "unit"
        if name == "clear":
            place = self.method_place(e, code, env)
            self.hoist_line(self.indent, "%s = \"\"" % place)
            return "", "unit"
        if name == "parse":
            self.diag(e["line"], "unsupported",
                      "parse::<T>() is not converted; handle "
                      "the error case explicitly")
        self.diag(e["line"], "unknown-call",
                  "method %s is not converted" % name)

    def vec_method(self, e, code, ty, env):
        name = e["name"]
        args = e["args"]
        elem = ty[6:-1] if ty.startswith("slice[") else ty[4:-1]
        if ty.startswith("slice[") and name in (
                "push", "insert", "remove", "clear", "truncate",
                "sort", "sort_unstable", "reverse", "swap", "pop"):
            self.diag(e["line"], "container-boundary",
                      "slice parameter is read-only; .%s() "
                      "mutation is not converted" % name)
        if name in ("push", "insert", "remove", "clear",
                    "truncate") \
                and (self._array_tag(e["obj"], env)
                     or self._ref_array_tag(e["obj"], env)):
            self.diag(e["line"], "unsupported",
                      "fixed arrays have no .%s() (that is a "
                      "Vec method); declare a Vec" % name)
        if name == "len":
            return "len(%s)" % code, "int"
        if name == "is_empty":
            return "(len(%s) == 0)" % code, "bool"
        if name == "push":
            place = self.method_place(e, code, env)
            val, vty = self.emit_expr(args[0], env, want=elem)
            val = self.coerce(val, vty, elem, e["line"])
            self.hoist_line(self.indent, "push(%s, %s)"
                            % (place, val))
            return "", "unit"
        if name == "pop":
            self.diag(e["line"], "unsupported",
                      "pop() returns Option; use "
                      "pop().unwrap() or pop().unwrap_or(d)")
        if name == "insert":
            place = self.method_place(e, code, env)
            self._allow_usize_arith(args[0])
            idx, _ = self.emit_expr(args[0], env)
            idx = self.temp_if_needed(idx)
            val, vty = self.emit_expr(args[1], env, want=elem)
            val = self.coerce(val, vty, elem, e["line"])
            val = self.temp_if_needed(val)
            self.panic_guard(
                "%s >= 0 && %s <= len(%s)" % (idx, idx, place),
                "insertion index out of bounds")
            self.hoist_line(self.indent, "insert(%s, %s, %s)"
                            % (place, idx, val))
            return "", "unit"
        if name == "remove":
            place = self.method_place(e, code, env)
            self._allow_usize_arith(args[0])
            idx, _ = self.emit_expr(args[0], env)
            idx = self.temp_if_needed(idx)
            self.panic_guard(
                "%s >= 0 && %s < len(%s)" % (idx, idx, place),
                "removal index out of bounds")
            return "remove_at(%s, %s)" % (place, idx), elem
        if name == "clear":
            place = self.method_place(e, code, env)
            self.hoist_line(self.indent, "clear(%s)" % place)
            return "", "unit"
        if name == "truncate":
            place = self.method_place(e, code, env)
            n_code, _ = self.emit_expr(args[0], env)
            tmp = self.fresh()
            self.hoist_line(self.indent, "let %s = %s"
                            % (tmp, n_code))
            # A negative count is a huge usize: no-op.
            self.hoist_line(
                self.indent,
                "if %s >= 0 && %s < len(%s) { "
                "truncate(%s, %s) }"
                % (tmp, tmp, place, place, tmp))
            return "", "unit"
        if name == "contains":
            arg = args[0]
            if arg["kind"] == "ref":
                arg = arg["expr"]
            val, vty = self.emit_expr(arg, env)
            val = self.temp_if_needed(val)
            tmp = self.fresh()
            idx = self.fresh()
            self.hoist_line(self.indent, "let mut %s = false"
                            % tmp)
            self.hoist_line(self.indent,
                            "for %s in %s {" % (idx, code))
            self.hoist_line(self.indent + 1,
                            "if %s == %s { %s = true }"
                            % (idx, val, tmp))
            self.hoist_line(self.indent, "}")
            return tmp, "bool"
        if name in ("sort", "sort_unstable"):
            place = self.method_place(e, code, env)
            fn = "sort" if elem == "int" else "sort_strings"
            self.hoist_line(self.indent, "%s(%s)" % (fn, place))
            return "", "unit"
        if name == "reverse":
            place = self.method_place(e, code, env)
            self.hoist_line(self.indent, "reverse(%s)" % place)
            return "", "unit"
        if name == "swap":
            place = self.method_place(e, code, env)
            self._allow_usize_arith(args[0])
            a, _ = self.emit_expr(args[0], env)
            a = self.temp_if_needed(a)
            self._allow_usize_arith(args[1])
            b, _ = self.emit_expr(args[1], env)
            b = self.temp_if_needed(b)
            self.panic_guard(
                "%s >= 0 && %s < len(%s) && %s >= 0 && "
                "%s < len(%s)" % (a, a, place, b, b, place),
                "swap index out of bounds")
            self.hoist_line(self.indent, "swap(%s, %s, %s)"
                            % (place, a, b))
            return "", "unit"
        if name == "clone":
            tmp = self.fresh()
            seed = "[0]" if elem == "int" else '[""]'
            self.hoist_line(self.indent, "let mut %s = %s"
                            % (tmp, seed))
            self.hoist_line(self.indent, "truncate(%s, 0)" % tmp)
            idx = self.fresh()
            self.hoist_line(self.indent, "for %s in %s {"
                            % (idx, code))
            self.hoist_line(self.indent + 1, "push(%s, %s)"
                            % (tmp, idx))
            self.hoist_line(self.indent, "}")
            return tmp, "vec[%s]" % elem
        if name == "to_vec":
            return "copy(%s)" % code, "vec[%s]" % elem
        if name == "join":
            if elem != "string":
                self.diag(e["line"], "type-mismatch",
                          "join needs Vec<String>")
            sep = self.arg_str(args[0], env)
            return "join(%s, %s)" % (code, sep), "string"
        if name == "get":
            self.diag(e["line"], "unsupported",
                      "get() returns Option; use "
                      "get(i).copied().unwrap_or(d)")
        if name in ("first", "last"):
            self.diag(e["line"], "unsupported",
                      "%s() returns Option; use "
                      "%s().unwrap_or(d)" % (name, name))
        if name == "capacity":
            self.diag(e["line"], "unsupported",
                      "capacity() is not converted")
        self.diag(e["line"], "unknown-call",
                  "method %s is not converted" % name)

    def map_method(self, e, code, env):
        name = e["name"]
        args = e["args"]
        if name == "len":
            return "map_len(%s)" % code, "int"
        if name == "is_empty":
            return "(map_len(%s) == 0)" % code, "bool"
        if name == "contains_key":
            key = self.arg_str(args[0], env)
            return "map_has(%s, %s)" % (code, key), "bool"
        if name == "insert":
            place = self.method_place(e, code, env)
            key = self.arg_str(args[0], env)
            val, vty = self.emit_expr(args[1], env)
            val = self.coerce(val, vty, "int", e["line"])
            self.hoist_line(self.indent, "map_set(%s, %s, %s)"
                            % (place, key, val))
            return "", "unit"
        if name == "get":
            self.diag(e["line"], "unsupported",
                      "get() returns Option; use "
                      "get(k).copied().unwrap_or(d) or m[k]")
        if name == "remove":
            place = self.method_place(e, code, env)
            key = self.temp_if_needed(
                self.arg_str(args[0], env))
            tmp = self.fresh()
            k = self.fresh()
            self.hoist_line(self.indent, "let mut %s = map_new()"
                            % tmp)
            self.hoist_line(self.indent,
                            "for %s in map_keys(%s) {" % (k, place))
            self.hoist_line(self.indent + 1,
                            "if %s != %s { map_set(%s, %s, "
                            "map_get(%s, %s)) }"
                            % (k, key, tmp, k, place, k))
            self.hoist_line(self.indent, "}")
            self.hoist_line(self.indent, "%s = %s" % (place, tmp))
            return "", "unit"
        if name == "clear":
            place = self.method_place(e, code, env)
            self.hoist_line(self.indent, "%s = map_new()" % place)
            return "", "unit"
        if name == "clone":
            tmp = self.fresh()
            k = self.fresh()
            self.hoist_line(self.indent, "let mut %s = map_new()"
                            % tmp)
            self.hoist_line(self.indent,
                            "for %s in map_keys(%s) {" % (k, code))
            self.hoist_line(self.indent + 1,
                            "map_set(%s, %s, map_get(%s, %s))"
                            % (tmp, k, code, k))
            self.hoist_line(self.indent, "}")
            return tmp, "map[string]int"
        if name in ("keys", "values", "iter"):
            self.diag(e["line"], "map-order",
                      "iterating a HashMap is not converted "
                      "(Rust order is randomized); collect keys, "
                      "sort them, then iterate")
        if name == "entry":
            self.diag(e["line"], "unsupported",
                      "entry API only converts as "
                      "*m.entry(k).or_insert(v) += x")
        self.diag(e["line"], "unknown-call",
                  "method %s is not converted" % name)

    def num_method(self, e, code, ty, env):
        name = e["name"]
        args = e["args"]
        if name == "to_string":
            if ty == "int":
                return "str(%s)" % code, "string"
            if ty == "float":
                self.helper("rs_ftoa")
                return "rs_ftoa(%s)" % code, "string"
            self.helper("rs_bool_str")
            return "rs_bool_str(%s)" % code, "string"
        if name == "clone":
            return code, ty
        if ty == "int":
            if name == "abs":
                self.helper("rs_abs")
                return "rs_abs(%s)" % code, "int"
            if name == "pow":
                exp, _ = self.emit_expr(args[0], env)
                self.helper("rs_pow")
                return "rs_pow(%s, %s)" % (code, exp), "int"
            if name in ("min", "max"):
                other, _ = self.emit_expr(args[0], env)
                return "%s(%s, %s)" % (name, code, other), "int"
            if name in ("wrapping_add", "wrapping_sub",
                        "wrapping_mul"):
                other, _ = self.emit_expr(args[0], env)
                op = {"wrapping_add": "+", "wrapping_sub": "-",
                      "wrapping_mul": "*"}[name]
                return "(%s %s %s)" % (code, op, other), "int"
            if name == "wrapping_neg":
                return "(-%s)" % code, "int"
            if name == "wrapping_div":
                code = self.temp_if_needed(code)
                other, _ = self.emit_expr(args[0], env)
                other = self.temp_if_needed(other)
                tmp = self.fresh()
                self.hoist_line(self.indent, "let mut %s = 0"
                                % tmp)
                self.helper("rs_div")
                self.hoist_line(
                    self.indent,
                    "if %s == 0 - 9223372036854775807 - 1 && "
                    "%s == 0 - 1 { %s = %s } else { %s = "
                    "rs_div(%s, %s) }"
                    % (code, other, tmp, code, tmp, code, other))
                return tmp, "int"
            if name == "wrapping_rem":
                code = self.temp_if_needed(code)
                other, _ = self.emit_expr(args[0], env)
                other = self.temp_if_needed(other)
                tmp = self.fresh()
                self.hoist_line(self.indent, "let mut %s = 0"
                                % tmp)
                self.helper("rs_rem")
                self.hoist_line(
                    self.indent,
                    "if %s == 0 - 9223372036854775807 - 1 && "
                    "%s == 0 - 1 { %s = 0 } else { %s = "
                    "rs_rem(%s, %s) }"
                    % (code, other, tmp, tmp, code, other))
                return tmp, "int"
            if name.startswith("checked_") \
                    or name.startswith("saturating_") \
                    or name.startswith("overflowing_"):
                self.diag(e["line"], "unsupported",
                          "%s is not converted; plain arithmetic "
                          "wraps (release semantics)" % name)
        if ty == "float":
            if name == "sqrt":
                return "sqrt(%s)" % code, "float"
            if name == "floor":
                return "floor(%s)" % code, "float"
            if name == "ceil":
                return "ceil(%s)" % code, "float"
            if name == "abs":
                tmp = self.fresh()
                self.hoist_line(self.indent, "let mut %s = %s"
                                % (tmp, code))
                # -0.0 abs is 0.0, and -0.0 < 0.0 is false.
                self.hoist_line(
                    self.indent,
                    "if %s < 0.0 || (%s == 0.0 && "
                    "1.0 / %s < 0.0) { %s = 0.0 - %s }"
                    % (tmp, tmp, tmp, tmp, tmp))
                return tmp, "float"
            if name == "is_nan":
                return "is_nan(%s)" % code, "bool"
            if name == "is_infinite":
                return "is_inf(%s)" % code, "bool"
            if name == "is_finite":
                return "is_finite(%s)" % code, "bool"
            if name == "powi":
                # Repeated multiplication (matching how a
                # constant exponent is expanded), reciprocal
                # for negative exponents.
                base = self.temp(code)
                exp, _ = self.emit_expr(args[0], env)
                exp = self.temp(exp, mut=True)
                tmp = self.fresh()
                neg = self.fresh()
                idx = self.fresh()
                ind = self.indent
                self.hoist_line(ind, "let mut %s = 1.0" % tmp)
                self.hoist_line(ind, "let mut %s = %s < 0"
                                % (neg, exp))
                self.hoist_line(ind, "if %s { %s = 0 - %s }"
                                % (neg, exp, exp))
                self.hoist_line(ind, "for %s in 0..%s {"
                                % (idx, exp))
                self.hoist_line(ind + 1, "%s = %s * %s"
                                % (tmp, tmp, base))
                self.hoist_line(ind, "}")
                self.hoist_line(ind,
                                "if %s { %s = 1.0 / %s }"
                                % (neg, tmp, tmp))
                return tmp, "float"
        self.diag(e["line"], "unknown-call",
                  "method %s is not converted" % name)

    # ---------- macros ----------
    def format_value(self, code, ty, spec, line):
        # spec: None, '?' debug, '.N' fixed, width handled outside
        if spec == "?":
            if ty == "int":
                return "str(%s)" % code
            if ty == "bool":
                self.helper("rs_bool_str")
                return "rs_bool_str(%s)" % code
            if ty == "float":
                self.helper("rs_ftoa_debug")
                return "rs_ftoa_debug(%s)" % code
            if ty == "string":
                self.helper("rs_quote")
                return "rs_quote(%s)" % code
            self.diag(line, "unsupported",
                      "Debug formatting of %s is not converted; "
                      "print the fields" % ty)
        if spec is not None and spec.startswith("."):
            places = spec[1:].rstrip("?")
            if not places.isdigit() or int(places) > 60:
                self.diag(line, "unsupported",
                          "format specifier %r is not converted"
                          % (":" + spec))
            if ty == "float":
                self.helper("rs_fixed")
                return "rs_fixed(%s, %s)" % (code, places)
            if ty == "string" and not spec.endswith("?"):
                self.helper("rs_pad")
                return "rs_trunc_chars(%s, %s)" % (code, places)
            self.diag(line, "unsupported",
                      "precision formatting of %s is not "
                      "converted" % ty)
        if spec:
            self.diag(line, "unsupported",
                      "format specifier %r is not converted; "
                      "use plain {}" % (":" + spec))
        if ty == "int":
            return "str(%s)" % code
        if ty == "bool":
            self.helper("rs_bool_str")
            return "rs_bool_str(%s)" % code
        if ty == "float":
            self.helper("rs_ftoa")
            return "rs_ftoa(%s)" % code
        if ty == "string":
            return code
        self.diag(line, "type-mismatch",
                  "cannot format %s with {}; print the fields"
                  % ty)

    def emit_format(self, e, env):
        """Returns Ache string expression code for format args."""
        args = e["args"] or []
        if not args:
            return '""'
        fmt_node = args[0]
        if fmt_node["kind"] != "str":
            self.diag(e["line"], "syntax",
                      "format string must be a literal")
        fmt = fmt_node["value"]
        # Arguments in source order: (key, node). Positional
        # keys are assigned among positional args only.
        arg_list = []
        pos = 0
        seen_named = set()
        for a in args[1:]:
            if a["kind"] == "namedarg":
                if a["name"] in seen_named:
                    self.diag(e["line"], "syntax",
                              "duplicate format argument %s"
                              % a["name"])
                seen_named.add(a["name"])
                arg_list.append((a["name"], a["expr"]))
            else:
                arg_list.append((str(pos), a))
                pos += 1
        # parse format string
        pieces = []  # ("lit", text) or
        # ("arg", key, spec, width, align, fill, sign, zero)
        i = 0
        lit = []
        auto_idx = 0
        used = {}
        while i < len(fmt):
            c = fmt[i]
            if c == "{":
                if i + 1 < len(fmt) and fmt[i + 1] == "{":
                    lit.append("{")
                    i += 2
                    continue
                j = fmt.find("}", i)
                if j < 0:
                    self.diag(e["line"], "syntax",
                              "unclosed format placeholder")
                inner = fmt[i + 1:j]
                if lit:
                    pieces.append(("lit", "".join(lit)))
                    lit = []
                if ":" in inner:
                    key, spec = inner.split(":", 1)
                else:
                    key, spec = inner, None
                width = align = fill = sign = None
                zero = False
                if spec:
                    m = re.fullmatch(
                        r"(?:(.)?([<>^]))?([+-])?(0)?"
                        r"([0-9]+)?(?:\.([0-9]+))?(\?)?",
                        spec)
                    if not m:
                        self.diag(
                            e["line"], "unsupported",
                            "format specifier %r is not "
                            "converted" % (":" + spec))
                    fill, align_s, sign, zero_s, width_s, \
                        prec, debug = m.groups()
                    if align_s:
                        align = {"<": 0, ">": 1, "^": 2}[align_s]
                    zero = zero_s is not None
                    if width_s:
                        width = int(width_s)
                        if width > 100000:
                            self.diag(
                                e["line"], "unsupported",
                                "format width is too large")
                    spec = None
                    if prec is not None:
                        spec = "." + prec + (debug or "")
                    elif debug:
                        spec = "?"
                if key == "":
                    key = str(auto_idx)
                    auto_idx += 1
                used[key] = used.get(key, 0) + 1
                pieces.append(("arg", key, spec, width, align,
                               fill, sign, zero))
                i = j + 1
                continue
            if c == "}":
                if i + 1 < len(fmt) and fmt[i + 1] == "}":
                    lit.append("}")
                    i += 2
                    continue
                self.diag(e["line"], "syntax",
                          "unmatched } in format string")
            lit.append(c)
            i += 1
        if lit:
            pieces.append(("lit", "".join(lit)))
        for key, _ in arg_list:
            if key not in used:
                self.diag(e["line"], "syntax",
                          "unused format argument %s" % key)
        # Evaluate each argument once, in source order, and
        # temp it: placeholders may reuse or reorder them.
        arg_vals = {}
        seq = self.emit_seq([(node_, None)
                             for _, node_ in arg_list], env)
        for (key, _), (code, ty) in zip(arg_list, seq):
            if not self.is_simple(code):
                code = self.temp(code)
            arg_vals[key] = (code, ty)
        out = []
        for piece in pieces:
            if piece[0] == "lit":
                if piece[1]:
                    out.append(ache_str(piece[1]))
                continue
            _, key, spec, width, align, fill, sign, zero = piece
            if key in arg_vals:
                code, ty = arg_vals[key]
            elif key in env:
                ty, an = env[key][0], env[key][1]
                code = an
            elif key in self.consts:
                code, ty = key, self.consts[key]
            else:
                self.diag(e["line"], "syntax",
                          "format argument %r not found" % key)
            text = self.format_value(code, ty, spec, e["line"])
            numeric = ty in ("int", "float")
            if sign == "+" and numeric:
                self.helper("rs_pad")
                text = "rs_plus(%s)" % text
            if width is not None:
                self.helper("rs_pad")
                if zero and numeric and fill is None:
                    text = "rs_zero_pad(%s, %d)" % (text, width)
                else:
                    if align is None:
                        align = 1 if numeric else 0
                    text = "rs_pad(%s, %d, %d, %s)" % (
                        text, width, align,
                        ache_str(fill or " "))
            out.append(text)
        if not out:
            return '""'
        return "(" + " + ".join(out) + ")"

    def emit_macro(self, e, env, want=None):
        name = e["name"]
        if name == "vec":
            if e["repeat"] is not None:
                elem, cnt = e["repeat"]
                return self.emit_vec_repeat(elem, cnt, env, want,
                                            e["line"])
            return self.emit_arraylit(e["elems"] or [], env, want,
                                      e["line"])
        if name in ("println", "eprintln", "print", "eprint"):
            args = e["args"] or []
            if name in ("print", "eprint"):
                # only with trailing literal newline
                if not args or args[0]["kind"] != "str" \
                        or not args[0]["value"].endswith("\n"):
                    self.diag(e["line"], "unsupported",
                              "%s! without a trailing newline is "
                              "not converted; use println!"
                              % name)
                args = [dict(args[0],
                             value=args[0]["value"][:-1])] \
                    + list(args[1:])
                e2 = dict(e, args=args)
                text = self.emit_format(e2, env)
            else:
                text = self.emit_format(e, env)
            fn = "eprint" if name.startswith("e") else "print"
            self.hoist_line(self.indent, "%s(%s)" % (fn, text))
            return "", "unit"
        if name == "format":
            return self.emit_format(e, env), "string"
        if name == "panic":
            args = e["args"] or []
            if args:
                text = self.emit_format(e, env)
                self.hoist_line(self.indent, "eprint(%s)" % text)
            else:
                self.hoist_line(self.indent,
                                "eprint(\"explicit panic\")")
            self.hoist_line(self.indent, "exit(101)")
            return "", "unit"
        if name == "assert":
            args = e["args"] or []
            code, ty = self.emit_expr(args[0], env)
            self.hoist_line(self.indent, "if !(%s) {" % code)
            if len(args) > 1:
                e2 = dict(e, args=args[1:])
                text = self.emit_format(e2, env)
                self.hoist_line(self.indent + 1,
                                "eprint(%s)" % text)
            self.hoist_line(self.indent + 1, "exit(101)")
            self.hoist_line(self.indent, "}")
            return "", "unit"
        if name in ("assert_eq", "assert_ne"):
            args = e["args"] or []
            (lc, lt), (rc, rt) = self.emit_seq(
                [(args[0], None), (args[1], None)], env)
            op = "!=" if name == "assert_eq" else "=="
            self.hoist_line(self.indent,
                            "if %s %s %s {" % (lc, op, rc))
            if len(args) > 2:
                e2 = dict(e, args=args[2:])
                text = self.emit_format(e2, env)
                self.hoist_line(self.indent + 1,
                                "eprint(%s)" % text)
            else:
                self.hoist_line(self.indent + 1,
                                "eprint(\"assertion failed\")")
            self.hoist_line(self.indent + 1, "exit(101)")
            self.hoist_line(self.indent, "}")
            return "", "unit"
        if name in ("todo", "unimplemented", "unreachable"):
            args = e["args"] or []
            if args:
                text = self.emit_format(e, env)
                self.hoist_line(self.indent, "eprint(%s)" % text)
            else:
                msg = {"todo": "not yet implemented",
                       "unimplemented": "not implemented",
                       "unreachable": "internal error: "
                       "entered unreachable code"}[name]
                self.hoist_line(self.indent,
                                "eprint(%s)" % ache_str(msg))
            self.hoist_line(self.indent, "exit(101)")
            return "", "unit"
        self.diag(e["line"], "unsupported",
                  "macro %s! is not converted" % name)


def convert_rust(source, name="library"):
    try:
        return Converter(source, name).run()
    except RecursionError:
        return {"ok": False, "ache_code": None,
                "diagnostics": [{
                    "line": 0, "code": "unsupported",
                    "message": "input is nested too deeply"}]}
    except (IndexError, KeyError, TypeError, ValueError,
            AttributeError):
        # Malformed input reaching a converter assumption is
        # a clean refusal, never a crash or wrong code.
        return {"ok": False, "ache_code": None,
                "diagnostics": [{
                    "line": 0, "code": "syntax",
                    "message": "could not parse this Rust "
                    "input"}]}
