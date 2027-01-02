"""Go -> Ache conversion engine.

Implementation behind the MCP ``convert_library`` tool (language
``go``). Deliberately not a user-facing CLI: agents call it through
the MCP server in ``server.py`` (see docs/mcp.md).

Contract: convert what is provably equivalent, refuse the rest with
per-line diagnostics. Never emit silently-wrong code. Go is typed,
so unlike Python/JavaScript there is no type inference guessing:
declared types drive emission, and anything outside the supported
subset (goroutines, channels, interfaces, generics, pointers,
reflection, multiple return values, ...) is refused by name.
Two runtime guards remain where Ache has no equivalent:
strings.ToUpper/ToLower and %q on non-ASCII input exit(2)
instead of silently applying ASCII-only rules.
"""

import re
from fractions import Fraction

KEYWORDS = {
    "break", "case", "chan", "const", "continue", "default", "defer",
    "else", "fallthrough", "for", "func", "go", "goto", "if",
    "import", "interface", "map", "package", "range", "return",
    "select", "struct", "switch", "type", "var",
}
# Names that cannot be emitted as-is in Ache.
RESERVED = {
    "fn", "let", "mut", "if", "else", "while", "for", "in", "return",
    "break", "continue", "struct", "enum", "match", "true", "false",
    "print", "len", "push", "pop", "slice", "str", "chr", "join",
    "split", "fields", "upper", "lower", "trim", "contains",
    "starts_with", "ends_with", "index_of", "replace", "repeat",
    "map_new", "map_get", "map_has", "map_set", "map_len",
    "map_keys", "sort", "sort_strings", "reverse", "abs", "min",
    "max", "floor", "ceil", "sqrt", "parse_int", "parse_float",
    "str_float", "byte_at", "exit", "arg", "arg_count",
}
RESERVED |= {"remove_at", "insert", "clear", "truncate", "swap", "read_file", "write_file", "eprint", "map_remove", "last_index_of", "index_of_from", "count", "is_digit", "is_alpha", "is_space", "is_upper", "is_lower", "is_hex_digit", "is_nan", "is_inf", "is_finite", "map_get_or", "to_int", "to_float", "parse_int_or", "parse_float_or", "round", "trunc", "strip_prefix", "strip_suffix", "split_once", "rsplit_once", "trim_chars", "pad_left", "pad_right", "trim_start", "trim_end", "lines", "env_get", "env_has", "env_set", "env_unset", "cwd", "chdir", "pid", "append_file", "read_line", "read_stdin", "write_bytes", "append_bytes", "make_executable", "now_ms", "monotonic_ms", "sleep_ms", "gcd", "lcm", "clamp", "signum", "pow_int", "capitalize", "is_alnum", "list_dir", "path_join", "path_dir", "path_base", "path_ext", "path_stem", "to_bytes", "from_bytes", "file_exists", "is_dir", "is_file", "file_size", "file_readable", "mkdir", "mkdir_all", "remove_file", "rename_file", "copy_file", "copy", "map_values", "read_bytes", "random_bytes", "remove_dir", "arena_mark", "arena_reset", "arena_promote", "file_mode", "is_symlink", "set_file_mode", "umask_set", "proc_run", "send", "recv", "close", "map", "Option", "Result", "Ok", "Err", "void", "never", "array", "and", "or", "not", "rlimit_get", "rlimit_set", "peak_rss_bytes", "cpu_time_ms", "symlink_create", "fifo_create", "map_get_opt"}
SUPPORTED_IMPORTS = {"fmt", "strings", "strconv", "sort", "math"}
SCALARS = {"int": "int", "int64": "int", "float64": "float",
           "bool": "bool", "string": "string", "byte": "byte",
           "rune": "rune"}
# Integer types Ache stores in its int64. byte/rune keep their
# Go width in the converter's type system so arithmetic and
# conversions wrap exactly as Go does.
INTLIKE = ("int", "byte", "rune")
# Go integer types whose width Ache (int64) cannot reproduce.
NARROW_INTS = {"int8", "int16", "int32", "uint", "uint8", "uint16",
               "uint32", "uint64", "uintptr", "float32",
               "complex64", "complex128"}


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
    r"""Ache expression for a decoded Go string.

    Byte escapes (\xNN, \NNN) are stored during decoding as
    lone surrogates U+DC80..U+DCFF (surrogateescape style) so
    they stay distinct from the same code point written as a
    Unicode escape: "\xff" is the single byte 0xFF, "\u00ff"
    is U+00FF encoded in UTF-8 as two bytes. A raw U+00FF in
    the emitted source would be written back out as UTF-8 and
    silently expand, so byte-escape bytes are emitted as
    chr(N) pieces joined to the literal parts.
    """
    parts = []
    out = []
    for ch in s:
        o = ord(ch)
        if 0xDC80 <= o <= 0xDCFF:
            parts.append('"' + "".join(out) + '"')
            out = []
            parts.append("chr(%d)" % (o - 0xDC00))
        elif ch == '"':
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
            # Raw bytes: Ache literals accept raw control and
            # UTF-8 bytes; only NUL is unrepresentable (refused
            # at the literal site). Ache has no \x escape.
            out.append(ch)
    parts.append('"' + "".join(out) + '"')
    parts = [x for x in parts if x != '""'] or ['""']
    if len(parts) == 1:
        return parts[0]
    return "(" + " + ".join(parts) + ")"



# ---------------- tokenizer ----------------

class Tok:
    __slots__ = ("kind", "val", "line")

    def __init__(self, kind, val, line):
        self.kind = kind
        self.val = val
        self.line = line

    def __repr__(self):
        return "Tok(%s,%r,%d)" % (self.kind, self.val, self.line)


OPS = ["<<=", ">>=", "&^=", "...", ":=", "==", "!=", "<=", ">=",
       "&&", "||", "++", "--", "+=", "-=", "*=", "/=", "%=", "&=",
       "|=", "^=", "<<", ">>", "&^", "<-", "+", "-", "*", "/", "%",
       "&", "|", "^", "!", "<", ">", "=", "(", ")", "[", "]", "{",
       "}", ",", ".", ":", ";", "~"]


def _decode_go_string(src, i, line, diags):
    """src[i] == '"'. Returns (text, next_i)."""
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
                      '"': '"', "'": "'", "a": "\a", "b": "\b",
                      "f": "\f", "v": "\v"}
            if e in simple:
                out.append(simple[e])
                i += 1
            elif e == "x":
                try:
                    b = int(src[i + 1:i + 3], 16)
                except ValueError:
                    diags.append(Diag(line, "syntax",
                                      "bad \\x escape"))
                    b = 0
                out.append(chr(0xDC00 + b) if b >= 128
                           else chr(b))
                i += 3
            elif e == "u":
                out.append(chr(int(src[i + 1:i + 5], 16)))
                i += 5
            elif e == "U":
                out.append(chr(int(src[i + 1:i + 9], 16)))
                i += 9
            elif e in "01234567":
                b = int(src[i:i + 3], 8)
                if b > 255:
                    diags.append(Diag(line, "syntax",
                                      "octal escape out of "
                                      "range"))
                    b = 255
                out.append(chr(0xDC00 + b) if b >= 128
                           else chr(b))
                i += 3
            else:
                diags.append(Diag(line, "syntax",
                                  "unknown escape \\%s" % e))
                i += 1
        else:
            out.append(c)
            i += 1
    diags.append(Diag(line, "syntax", "unterminated string literal"))
    return "".join(out), i


def _decode_rune(src, i, line, diags):
    """src[i] == "'". Returns (code point, next_i)."""
    i += 1
    if i >= len(src):
        diags.append(Diag(line, "syntax", "unterminated rune literal"))
        return 0, i
    if src[i] == "\\":
        # Reuse string decoding on a synthetic quoted form.
        j = i + 1
        while j < len(src) and src[j] != "'":
            j += 1
        text, _ = _decode_go_string('"' + src[i:j] + '"', 0, line,
                                    diags)
        if not text:
            return 0, j + 1
        if len(text) != 1:
            diags.append(Diag(line, "syntax",
                              "rune literal holds more than "
                              "one character"))
        o = ord(text[0])
        if 0xDC80 <= o <= 0xDCFF:
            o -= 0xDC00
        return o, j + 1
    ch = src[i]
    j = i + 1
    if j < len(src) and src[j] == "'":
        return ord(ch), j + 1
    diags.append(Diag(line, "syntax", "malformed rune literal"))
    return ord(ch), j


def tokenize(src, diags):
    toks = []
    i = 0
    line = 1
    n = len(src)

    def can_end(t):
        if t is None:
            return False
        if t.kind in ("id", "num", "str", "rune"):
            return True
        return t.val in (")", "]", "}", "++", "--", "break",
                         "continue", "return", "fallthrough")

    while i < n:
        c = src[i]
        if c == "\n":
            if toks and can_end(toks[-1]):
                toks.append(Tok("semi", ";", line))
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
            end = src.find("*/", i + 2)
            if end < 0:
                diags.append(Diag(line, "syntax",
                                  "unterminated comment"))
                break
            line += src[i:end].count("\n")
            i = end + 2
            continue
        if c == '"':
            text, i = _decode_go_string(src, i, line, diags)
            toks.append(Tok("str", text, line))
            continue
        if c == "`":
            end = src.find("`", i + 1)
            if end < 0:
                diags.append(Diag(line, "syntax",
                                  "unterminated raw string"))
                break
            text = src[i + 1:end].replace("\r", "")
            line += text.count("\n")
            toks.append(Tok("str", text, line))
            i = end + 1
            continue
        if c == "'":
            cp, i = _decode_rune(src, i, line, diags)
            toks.append(Tok("rune", cp, line))
            continue
        if c.isdigit() or (c == "." and i + 1 < n
                           and src[i + 1].isdigit()):
            m = re.match(r"0[xX][0-9a-fA-F_]+|0[bB][01_]+|"
                         r"0[oO][0-7_]+|"
                         r"[0-9][0-9_]*(\.[0-9_]*)?([eE][+-]?[0-9_]+)?|"
                         r"\.[0-9][0-9_]*([eE][+-]?[0-9_]+)?",
                         src[i:])
            text = m.group(0)
            i += len(text)
            if i < n and src[i] == "i":
                diags.append(Diag(line, "unsupported",
                                  "complex literals are not "
                                  "converted"))
                i += 1
            toks.append(Tok("num", text, line))
            continue
        if c.isalpha() or c == "_":
            m = re.match(r"[A-Za-z_][A-Za-z0-9_]*", src[i:])
            text = m.group(0)
            i += len(text)
            toks.append(Tok("id", text, line))
            continue
        matched = False
        for op in OPS:
            if src.startswith(op, i):
                if op == ";":
                    toks.append(Tok("semi", ";", line))
                else:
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


# ---------------- parser ----------------

class Parser:
    def __init__(self, toks, diags, struct_names):
        self.toks = toks
        self.i = 0
        self.diags = diags
        self.struct_names = struct_names

    def peek(self, k=0):
        return self.toks[min(self.i + k, len(self.toks) - 1)]

    def next(self):
        t = self.toks[self.i]
        if self.i < len(self.toks) - 1:
            self.i += 1
        return t

    def at(self, val):
        t = self.peek()
        return t.kind in ("op", "id", "semi") and t.val == val

    def accept(self, val):
        if self.at(val):
            return self.next()
        return None

    def expect(self, val):
        t = self.peek()
        if not self.at(val):
            self.fail(t, "syntax", "expected %r, got %r"
                      % (val, t.val or "end of file"))
        return self.next()

    def fail(self, tok, code, message):
        self.diags.append(Diag(tok.line, code, message))
        raise Refuse()

    def skip_semis(self):
        while self.peek().kind == "semi":
            self.next()

    # ----- types: returned as strings like int, []int,
    # map[string]int, struct:Rect, builder, or ("bad", why) -----
    def parse_type(self):
        t = self.peek()
        if t.val == "[":
            self.next()
            if self.accept("]"):
                elem = self.parse_type()
                return "[]" + elem
            # fixed-size array
            self.fail(t, "unsupported-type",
                      "fixed-size arrays are not converted; "
                      "use a slice")
        if t.val == "map":
            self.next()
            self.expect("[")
            key = self.parse_type()
            self.expect("]")
            val = self.parse_type()
            return "map[%s]%s" % (key, val)
        if t.val == "*":
            self.fail(t, "unsupported-type",
                      "pointer types are not converted")
        if t.val == "chan" or t.val == "<-":
            self.fail(t, "unsupported",
                      "channels are not converted")
        if t.val == "func":
            self.fail(t, "unsupported-type",
                      "function types are not converted")
        if t.val == "interface":
            self.fail(t, "unsupported-type",
                      "interfaces are not converted")
        if t.val == "struct":
            self.fail(t, "unsupported-type",
                      "anonymous structs are not converted; "
                      "declare a named struct type")
        if t.kind == "id":
            self.next()
            if self.accept("."):
                member = self.next()
                if t.val == "strings" and member.val == "Builder":
                    return "builder"
                self.fail(t, "unsupported-type",
                          "qualified type %s.%s is not converted"
                          % (t.val, member.val))
            if self.at("["):
                self.fail(t, "unsupported",
                          "generics are not converted")
            if t.val in SCALARS:
                return SCALARS[t.val]
            if t.val in NARROW_INTS:
                self.fail(t, "unsupported-type",
                          "%s has no exact Ache equivalent "
                          "(Ache int is int64, float is float64); "
                          "use int/int64/float64" % (t.val,))
            if t.val == "error" or t.val == "any":
                self.fail(t, "unsupported-type",
                          "%s is not converted" % (t.val,))
            return "struct:" + t.val
        self.fail(t, "syntax", "expected a type, got %r" % (t.val,))

    def parse_params(self):
        """Inside ( ... ) already consumed '('. Returns
        [(name, type)] and consumes ')'."""
        params = []
        self.skip_semis()
        if self.accept(")"):
            return params
        while True:
            # names type | type | name, name type
            save = self.i
            names = []
            ok = True
            while True:
                t = self.peek()
                if t.kind == "id" and t.val not in KEYWORDS:
                    names.append(self.next().val)
                    if self.accept(","):
                        continue
                    break
                ok = False
                break
            if ok and names:
                if self.at("..."):
                    self.fail(self.peek(), "unsupported",
                              "variadic parameters are not "
                              "converted")
                # A lone name followed by , or ) is a type-only
                # param (unnamed) -- not valid for our subset.
                if self.at(",") or self.at(")"):
                    self.fail(self.peek(), "unsupported",
                              "unnamed parameters are not "
                              "converted")
                ty = self.parse_type()
                for nm in names:
                    params.append((nm, ty))
            else:
                self.i = save
                self.fail(self.peek(), "unsupported",
                          "parameter form is not converted")
            if self.accept(","):
                continue
            self.expect(")")
            return params

    def parse_results(self):
        """After params. Returns type string or None (void).
        Multiple results are refused here."""
        t = self.peek()
        if t.val == "{" or t.kind == "semi" or t.kind == "eof":
            return None
        if t.val == "(":
            self.next()
            results = []
            while not self.at(")"):
                if (self.peek().kind == "id"
                        and self.peek(1).kind == "id"):
                    self.fail(t, "unsupported",
                              "named result parameters are "
                              "not converted; declare a "
                              "variable and return it")
                results.append(self.parse_type())
                if not self.accept(","):
                    break
            self.expect(")")
            if len(results) != 1:
                self.fail(t, "multiple-returns",
                          "multiple return values are not "
                          "converted; return a struct instead")
            return results[0]
        return self.parse_type()

    def parse_block(self):
        self.expect("{")
        stmts = []
        self.skip_semis()
        while not self.at("}"):
            if self.peek().kind == "eof":
                self.fail(self.peek(), "syntax", "unterminated block")
            stmts.append(self.parse_stmt())
            self.skip_semis()
        self.expect("}")
        return stmts

    def parse_expr_list(self):
        exprs = [self.parse_expr()]
        while self.accept(","):
            exprs.append(self.parse_expr())
        return exprs

    # ----- statements -----
    def parse_stmt(self):
        t = self.peek()
        if t.val == "{":
            return node("block", t.line, body=self.parse_block())
        if t.val == "if":
            return self.parse_if()
        if t.val == "for":
            return self.parse_for()
        if t.val == "switch":
            return self.parse_switch()
        if t.val == "return":
            self.next()
            if self.peek().kind == "semi" or self.at("}"):
                return node("return", t.line, exprs=[])
            return node("return", t.line,
                        exprs=self.parse_expr_list())
        if t.val in ("break", "continue"):
            self.next()
            if self.peek().kind == "id":
                self.fail(t, "unsupported",
                          "labeled %s is not converted" % (t.val,))
            return node(t.val, t.line)
        if t.val == "var" or t.val == "const":
            decls = self.parse_var_decl(top=False)
            return node("decl", t.line, decls=decls,
                        const=(t.val == "const"))
        if t.val == "go":
            self.fail(t, "unsupported",
                      "goroutines are not converted")
        if t.val == "defer":
            self.fail(t, "unsupported", "defer is not converted")
        if t.val == "select":
            self.fail(t, "unsupported", "select is not converted")
        if t.val == "goto":
            self.fail(t, "unsupported", "goto is not converted")
        if t.val == "fallthrough":
            self.fail(t, "unsupported",
                      "fallthrough is not converted")
        if t.val == "type":
            self.fail(t, "unsupported",
                      "local type declarations are not converted")
        # simple statement: assignment / := / ++ / call
        return self.parse_simple_stmt()

    def parse_simple_stmt(self):
        t = self.peek()
        lhs = self.parse_expr_list()
        nt = self.peek()
        if nt.val == ":=":
            self.next()
            rhs = self.parse_expr_list()
            return node("shortdecl", t.line, lhs=lhs, rhs=rhs)
        if nt.val == "=":
            self.next()
            rhs = self.parse_expr_list()
            return node("assign", t.line, lhs=lhs, rhs=rhs)
        if nt.val in ("+=", "-=", "*=", "/=", "%=", "&=", "|=",
                      "^=", "<<=", ">>=", "&^="):
            op = self.next().val[:-1]
            rhs = self.parse_expr()
            if len(lhs) != 1:
                self.fail(t, "syntax", "bad compound assignment")
            return node("compound", t.line, lhs=lhs[0], op=op,
                        rhs=rhs)
        if nt.val in ("++", "--"):
            self.next()
            if len(lhs) != 1:
                self.fail(t, "syntax", "bad increment")
            return node("incdec", t.line, lhs=lhs[0],
                        op=nt.val)
        if len(lhs) == 1:
            return node("exprstmt", t.line, expr=lhs[0])
        self.fail(t, "syntax", "expected a statement")

    def parse_if(self):
        t = self.expect("if")
        init = None
        # init statement ends with ';' before the condition.
        save = self.i
        try:
            first = self.parse_simple_stmt()
            if self.peek().kind == "semi":
                self.next()
                init = first
                cond = self.parse_expr()
            else:
                # It was just the condition expression.
                if first["kind"] != "exprstmt":
                    self.fail(t, "syntax", "bad if statement")
                cond = first["expr"]
        except Refuse:
            raise
        body = self.parse_block()
        els = None
        self.skip_semis()
        if self.accept("else"):
            if self.at("if"):
                els = [self.parse_if()]
            else:
                els = self.parse_block()
        return node("if", t.line, init=init, cond=cond, body=body,
                    els=els)

    def parse_for(self):
        t = self.expect("for")
        if self.at("{"):
            return node("for", t.line, init=None, cond=None,
                        post=None, body=self.parse_block())
        if self.at("range"):
            self.next()
            rng = self.parse_expr()
            return node("range", t.line, vars=[], declare=True,
                        expr=rng, body=self.parse_block())
        # range form: k [, v] (:=|=) range expr -- look ahead,
        # because parse_simple_stmt would choke on 'range'.
        j = self.i
        names = []
        while (self.toks[j].kind == "id"
               and self.toks[j].val not in KEYWORDS):
            names.append(self.toks[j])
            j += 1
            if self.toks[j].val == ",":
                j += 1
                continue
            break
        if (names and self.toks[j].val in (":=", "=")
                and self.toks[j + 1].val == "range"):
            declare = self.toks[j].val == ":="
            self.i = j + 2
            rng = self.parse_expr()
            vars_ = [node("ident", nm.line, name=nm.val)
                     for nm in names]
            return node("range", t.line, vars=vars_,
                        declare=declare, expr=rng,
                        body=self.parse_block())
        first = self.parse_simple_stmt()
        if self.peek().kind == "semi":
            self.next()
            cond = None
            if not self.at(";") and self.peek().kind != "semi":
                cond = self.parse_expr()
            if self.peek().kind == "semi":
                self.next()
            post = None
            if not self.at("{"):
                post = self.parse_simple_stmt()
            return node("for", t.line, init=first, cond=cond,
                        post=post, body=self.parse_block())
        if first["kind"] == "exprstmt" and self.at("{"):
            return node("for", t.line, init=None,
                        cond=first["expr"], post=None,
                        body=self.parse_block())
        self.fail(t, "syntax", "bad for statement")

    def parse_switch(self):
        t = self.expect("switch")
        init = None
        tag = None
        if not self.at("{"):
            first = self.parse_simple_stmt()
            if self.peek().kind == "semi":
                self.next()
                init = first
                if not self.at("{"):
                    tag = self.parse_expr()
            elif first["kind"] == "exprstmt":
                tag = first["expr"]
            else:
                self.fail(t, "syntax", "bad switch statement")
        self.expect("{")
        cases = []
        self.skip_semis()
        while not self.at("}"):
            ct = self.peek()
            if ct.val == "case":
                self.next()
                vals = self.parse_expr_list()
                self.expect(":")
            elif ct.val == "default":
                self.next()
                vals = None
                self.expect(":")
            else:
                self.fail(ct, "syntax",
                          "expected case or default in switch")
            body = []
            self.skip_semis()
            while not self.at("}") and self.peek().val not in (
                    "case", "default"):
                body.append(self.parse_stmt())
                self.skip_semis()
            cases.append((vals, body, ct.line))
        self.expect("}")
        return node("switch", t.line, init=init, tag=tag,
                    cases=cases)

    def parse_var_decl(self, top):
        kw = self.next()  # var / const
        decls = []
        if self.accept("("):
            self.skip_semis()
            while not self.at(")"):
                decls.append(self.parse_one_var(kw))
                self.skip_semis()
            self.expect(")")
        else:
            decls.append(self.parse_one_var(kw))
        return decls

    def parse_one_var(self, kw):
        names = []
        while True:
            t = self.next()
            if t.kind != "id":
                self.fail(t, "syntax", "expected a name")
            names.append(t.val)
            if not self.accept(","):
                break
        ty = None
        if not self.at("=") and self.peek().kind != "semi" \
                and not self.at(")"):
            ty = self.parse_type()
        exprs = []
        if self.accept("="):
            exprs = self.parse_expr_list()
        return {"names": names, "type": ty, "exprs": exprs,
                "line": kw.line}

    # ----- expressions -----
    def parse_expr(self):
        return self.parse_binary(1)

    BINPREC = {
        "||": 1, "&&": 2,
        "==": 3, "!=": 3, "<": 3, "<=": 3, ">": 3, ">=": 3,
        "+": 4, "-": 4, "|": 4, "^": 4,
        "*": 5, "/": 5, "%": 5, "<<": 5, ">>": 5, "&": 5,
        "&^": 5,
    }

    def parse_binary(self, min_prec):
        left = self.parse_unary()
        while True:
            t = self.peek()
            prec = self.BINPREC.get(t.val) if t.kind == "op" \
                else None
            if prec is None or prec < min_prec:
                return left
            self.next()
            right = self.parse_binary(prec + 1)
            left = node("binary", t.line, op=t.val, left=left,
                        right=right)

    def parse_unary(self):
        t = self.peek()
        if t.kind == "op" and t.val in ("-", "+", "!", "^"):
            self.next()
            return node("unary", t.line, op=t.val,
                        expr=self.parse_unary())
        if t.kind == "op" and t.val == "*":
            self.fail(t, "unsupported",
                      "pointer dereference is not converted")
        if t.kind == "op" and t.val == "&":
            self.fail(t, "unsupported",
                      "taking an address (&x) is not converted")
        if t.kind == "op" and t.val == "<-":
            self.fail(t, "unsupported",
                      "channel receive is not converted")
        return self.parse_postfix(self.parse_primary())

    def parse_postfix(self, expr):
        while True:
            t = self.peek()
            if t.val == ".":
                self.next()
                if self.accept("("):
                    self.fail(t, "unsupported",
                              "type assertions are not converted")
                member = self.next()
                if member.kind != "id":
                    self.fail(member, "syntax",
                              "expected a field or method name")
                expr = node("selector", t.line, expr=expr,
                            name=member.val)
                continue
            if t.val == "[":
                self.next()
                if self.accept(":"):
                    hi = None
                    if not self.at("]"):
                        hi = self.parse_expr()
                    self.expect("]")
                    expr = node("sliceexpr", t.line, expr=expr,
                                lo=None, hi=hi)
                    continue
                first = self.parse_expr()
                if self.accept(":"):
                    hi = None
                    if not self.at("]") and not self.at(":"):
                        hi = self.parse_expr()
                    if self.accept(":"):
                        self.fail(t, "unsupported",
                                  "three-index slices are not "
                                  "converted")
                    self.expect("]")
                    expr = node("sliceexpr", t.line, expr=expr,
                                lo=first, hi=hi)
                    continue
                self.expect("]")
                expr = node("index", t.line, expr=expr, index=first)
                continue
            if t.val == "(":
                self.next()
                args = []
                spread = False
                if not self.at(")"):
                    args = self.parse_expr_list()
                    if self.accept("..."):
                        spread = True
                self.expect(")")
                expr = node("call", t.line, func=expr, args=args,
                            spread=spread)
                continue
            return expr

    def parse_composite_body(self):
        """{ elem, k: v, ... } for composite literals."""
        self.expect("{")
        elems = []
        self.skip_semis()
        while not self.at("}"):
            first = self.parse_expr()
            if self.accept(":"):
                val = self.parse_expr()
                elems.append((first, val))
            else:
                elems.append((None, first))
            self.skip_semis()
            if not self.accept(","):
                break
            self.skip_semis()
        self.expect("}")
        return elems

    def parse_primary(self):
        t = self.peek()
        if t.kind == "num":
            self.next()
            return node("num", t.line, text=t.val)
        if t.kind == "str":
            self.next()
            return node("str", t.line, text=t.val)
        if t.kind == "rune":
            self.next()
            return node("rune", t.line, code=t.val)
        if t.val == "(":
            self.next()
            e = self.parse_expr()
            self.expect(")")
            return e
        if t.val == "[":
            # []T{...} composite or []byte(s) conversion
            ty = self.parse_type()
            if self.at("{"):
                elems = self.parse_composite_body()
                return node("composite", t.line, type=ty,
                            elems=elems)
            if ty in ("[]byte", "[]rune") and self.at("("):
                self.next()
                arg = self.parse_expr()
                self.expect(")")
                return node("convslice", t.line, type=ty,
                            arg=arg)
            self.fail(t, "unsupported",
                      "slice conversion is not converted")
        if t.val == "map":
            ty = self.parse_type()
            if self.at("{"):
                elems = self.parse_composite_body()
                return node("composite", t.line, type=ty,
                            elems=elems)
            self.fail(t, "syntax", "expected map literal")
        if t.val == "func":
            self.fail(t, "unsupported",
                      "function literals / closures are not "
                      "converted")
        if t.kind == "id":
            self.next()
            if t.val in ("true", "false"):
                return node("bool", t.line, val=(t.val == "true"))
            if t.val == "nil":
                return node("nil", t.line)
            if t.val == "iota":
                self.fail(t, "unsupported", "iota is not converted")
            if t.val == "make" and self.at("("):
                self.next()
                ty = self.parse_type()
                args = []
                while self.accept(","):
                    args.append(self.parse_expr())
                self.expect(")")
                return node("make", t.line, type=ty, args=args)
            if t.val in self.struct_names and self.at("{"):
                elems = self.parse_composite_body()
                return node("composite", t.line,
                            type="struct:" + t.val, elems=elems)
            return node("ident", t.line, name=t.val)
        self.fail(t, "syntax", "expected an expression, got %r"
                  % (t.val or "end of file"))


# ---------------- converter ----------------

HELPERS = {
    "go_bool_str": [
        "fn go_bool_str(b: bool) -> string {",
        "    if b { return \"true\" }",
        "    return \"false\"",
        "}",
        "",
    ],
    # Go %v float formatting: shortest %g, but integral values
    # print without ".0" and infinities as +Inf/-Inf, NaN as NaN.
    # str_float is shortest-roundtrip with Python-style ".0".
    "go_ftoa": [
        "fn go_ftoa(x: float) -> string {",
        "    if is_nan(x) {",
        "        return \"NaN\"",
        "    }",
        "    if is_inf(x) {",
        "        if x < 0.0 {",
        "            return \"-Inf\"",
        "        }",
        "        return \"+Inf\"",
        "    }",
        "    if x == 0.0 {",
        "        if 1.0 / x < 0.0 {",
        "            return \"-0\"",
        "        }",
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
        "    if digits == \"0\" {",
        "        if neg {",
        "            return \"-0\"",
        "        }",
        "        return \"0\"",
        "    }",
        "    let mut out = \"\"",
        "    if neg {",
        "        out = \"-\"",
        "    }",
        "    if exp < -4 || exp >= 6 {",
        "        out += slice(digits, 0, 1)",
        "        if len(digits) > 1 {",
        "            out += \".\" + slice(digits, 1, len(digits))",
        "        }",
        "        out += \"e\"",
        "        if exp < 0 {",
        "            out += \"-\"",
        "        } else {",
        "            out += \"+\"",
        "        }",
        "        let ae = abs(exp)",
        "        if ae < 10 {",
        "            out += \"0\"",
        "        }",
        "        out += str(ae)",
        "        return out",
        "    }",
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
    "go_strcmp": [
        "fn go_strcmp(a: string, b: string) -> int {",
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
    "go_div": [
        "fn go_div(a: int, b: int) -> int {",
        "    if a == 0 - 9223372036854775807 - 1 && b == 0 - 1 {",
        "        return a",
        "    }",
        "    return a / b",
        "}",
        "",
    ],
    "go_shl": [
        "fn go_shl(a: int, n: int) -> int {",
        "    if n < 0 { exit(2) }",
        "    if n >= 64 { return 0 }",
        "    return a << n",
        "}",
        "",
    ],
    "go_shr": [
        "fn go_shr(a: int, n: int) -> int {",
        "    if n < 0 { exit(2) }",
        "    if n >= 64 {",
        "        if a < 0 { return 0 - 1 }",
        "        return 0",
        "    }",
        "    return a >> n",
        "}",
        "",
    ],
    "go_rune_str": [
        "fn go_rune_str(r: int) -> string {",
        "    if r < 0 || r > 1114111 {",
        "        return chr(239) + chr(191) + chr(189)",
        "    }",
        "    if r >= 55296 && r <= 57343 {",
        "        return chr(239) + chr(191) + chr(189)",
        "    }",
        "    if r == 0 { exit(2) }",
        "    if r < 128 { return chr(r) }",
        "    if r < 2048 {",
        "        return chr(192 + r / 64) + chr(128 + r % 64)",
        "    }",
        "    if r < 65536 {",
        "        return chr(224 + r / 4096) + chr(128 + (r / 64) % 64) + chr(128 + r % 64)",
        "    }",
        "    return chr(240 + r / 262144) + chr(128 + (r / 4096) % 64) + chr(128 + (r / 64) % 64) + chr(128 + r % 64)",
        "}",
        "",
    ],
    "go_repeat": [
        "fn go_repeat(s: string, n: int) -> string {",
        "    if n < 0 { exit(2) }",
        "    return repeat(s, n)",
        "}",
        "",
    ],
    "go_bytes_str": [
        "fn go_bytes_str(xs: [int]) -> string {",
        "    let mut out = \"\"",
        "    let mut i = 0",
        "    while i < len(xs) {",
        "        if xs[i] == 0 { exit(2) }",
        "        out = out + chr(xs[i])",
        "        i += 1",
        "    }",
        "    return out",
        "}",
        "",
    ],
    "go_runes_str": [
        "fn go_runes_str(xs: [int]) -> string {",
        "    let mut out = \"\"",
        "    let mut i = 0",
        "    while i < len(xs) {",
        "        out = out + go_rune_str(xs[i])",
        "        i += 1",
        "    }",
        "    return out",
        "}",
        "",
    ],
    "go_decode_rune": [
        "fn go_decode_rune(s: string, i: int) -> int {",
        "    let n = go_rune_len(s, i)",
        "    if n == 1 {",
        "        if byte_at(s, i) < 128 { return byte_at(s, i) }",
        "        return 65533",
        "    }",
        "    if n == 2 { return (byte_at(s, i) - 192) * 64 + byte_at(s, i + 1) - 128 }",
        "    if n == 3 { return (byte_at(s, i) - 224) * 4096 + (byte_at(s, i + 1) - 128) * 64 + byte_at(s, i + 2) - 128 }",
        "    return (byte_at(s, i) - 240) * 262144 + (byte_at(s, i + 1) - 128) * 4096 + (byte_at(s, i + 2) - 128) * 64 + byte_at(s, i + 3) - 128",
        "}",
        "",
    ],
    "go_compare": [
        "fn go_compare(a: string, b: string) -> int {",
        "    let c = go_strcmp(a, b)",
        "    if c < 0 { return 0 - 1 }",
        "    if c > 0 { return 1 }",
        "    return 0",
        "}",
        "",
    ],
    "go_mod": [
        'fn go_mod(a: int, b: int) -> int {',
        '    if a == 0 - 9223372036854775807 - 1 && b == 0 - 1 {',
        '        return 0',
        '    }',
        '    return a % b',
        '}',
        '',
    ],
    # Byte length of the UTF-8 rune at s[i], matching
    # Go utf8.DecodeRuneInString (invalid = 1 byte).
    "go_rune_len": [
        'fn go_rune_len(s: string, i: int) -> int {',
        '    let b = byte_at(s, i)',
        '    if b < 128 { return 1 }',
        '    if b >= 194 && b <= 223 {',
        '        if i + 1 < len(s) {',
        '            let c = byte_at(s, i + 1)',
        '            if c >= 128 && c <= 191 { return 2 }',
        '        }',
        '        return 1',
        '    }',
        '    if b >= 224 && b <= 239 {',
        '        if i + 2 < len(s) {',
        '            let c = byte_at(s, i + 1)',
        '            let d = byte_at(s, i + 2)',
        '            let mut lo = 128',
        '            let mut hi = 191',
        '            if b == 224 { lo = 160 }',
        '            if b == 237 { hi = 159 }',
        '            if c >= lo && c <= hi && d >= 128 && d <= 191 { return 3 }',
        '        }',
        '        return 1',
        '    }',
        '    if b >= 240 && b <= 244 {',
        '        if i + 3 < len(s) {',
        '            let c = byte_at(s, i + 1)',
        '            let d = byte_at(s, i + 2)',
        '            let e = byte_at(s, i + 3)',
        '            let mut lo = 128',
        '            let mut hi = 191',
        '            if b == 240 { lo = 144 }',
        '            if b == 244 { hi = 143 }',
        '            if c >= lo && c <= hi && d >= 128 && d <= 191 && e >= 128 && e <= 191 { return 4 }',
        '        }',
        '        return 1',
        '    }',
        '    return 1',
        '}',
        '',
    ],
    # Byte length of the Go unicode.IsSpace rune at
    # s[i], or 0.
    "go_space_len": [
        'fn go_space_len(s: string, i: int) -> int {',
        '    let b = byte_at(s, i)',
        '    if b == 9 || b == 10 || b == 11 || b == 12 || b == 13 || b == 32 { return 1 }',
        '    if b == 194 && i + 1 < len(s) {',
        '        let c = byte_at(s, i + 1)',
        '        if c == 133 || c == 160 { return 2 }',
        '        return 0',
        '    }',
        '    if i + 2 < len(s) {',
        '        let c = byte_at(s, i + 1)',
        '        let d = byte_at(s, i + 2)',
        '        if b == 225 && c == 154 && d == 128 { return 3 }',
        '        if b == 226 && c == 128 && d >= 128 && d <= 138 { return 3 }',
        '        if b == 226 && c == 128 && (d == 168 || d == 169 || d == 175) { return 3 }',
        '        if b == 226 && c == 129 && d == 159 { return 3 }',
        '        if b == 227 && c == 128 && d == 128 { return 3 }',
        '    }',
        '    return 0',
        '}',
        '',
    ],
    "go_trim_space": [
        'fn go_trim_space(s: string) -> string {',
        '    let mut start = 0 - 1',
        '    let mut end = 0',
        '    let mut i = 0',
        '    while i < len(s) {',
        '        let sl = go_space_len(s, i)',
        '        if sl > 0 {',
        '            i += sl',
        '        } else {',
        '            if start < 0 { start = i }',
        '            i += go_rune_len(s, i)',
        '            end = i',
        '        }',
        '    }',
        '    if start < 0 { return "" }',
        '    return slice(s, start, end)',
        '}',
        '',
    ],
    "go_fields": [
        'fn go_fields(s: string) -> [string] {',
        '    let mut out = [""]',
        '    truncate(out, 0)',
        '    let mut i = 0',
        '    while i < len(s) {',
        '        let sl = go_space_len(s, i)',
        '        if sl > 0 {',
        '            i += sl',
        '        } else {',
        '            let start = i',
        '            while i < len(s) && go_space_len(s, i) == 0 {',
        '                i += go_rune_len(s, i)',
        '            }',
        '            push(out, slice(s, start, i))',
        '        }',
        '    }',
        '    return out',
        '}',
        '',
    ],
    "go_split": [
        'fn go_split(s: string, sep: string) -> [string] {',
        '    if sep != "" {',
        '        if s == "" {',
        '            let mut one = [""]',
        '            return one',
        '        }',
        '        return split(s, sep)',
        '    }',
        '    let mut out = [""]',
        '    truncate(out, 0)',
        '    if s == "" {',
        '        push(out, "")',
        '        return out',
        '    }',
        '    let mut i = 0',
        '    while i < len(s) {',
        '        let n = go_rune_len(s, i)',
        '        push(out, slice(s, i, i + n))',
        '        i += n',
        '    }',
        '    return out',
        '}',
        '',
    ],
    "go_replace_all": [
        'fn go_replace_all(s: string, old: string, new: string) -> string {',
        '    if old != "" { return replace(s, old, new) }',
        '    let mut out = new',
        '    let mut i = 0',
        '    while i < len(s) {',
        '        let n = go_rune_len(s, i)',
        '        out = out + slice(s, i, i + n) + new',
        '        i += n',
        '    }',
        '    return out',
        '}',
        '',
    ],
    "go_replace_n": [
        'fn go_replace_n(s: string, old: string, new: string, n: int) -> string {',
        '    if n == 0 { return s }',
        '    if old == "" {',
        '        if n < 0 {',
        '            let mut all = new',
        '            let mut j = 0',
        '            while j < len(s) {',
        '                let m = go_rune_len(s, j)',
        '                all = all + slice(s, j, j + m) + new',
        '                j += m',
        '            }',
        '            return all',
        '        }',
        '        let mut out = ""',
        '        let mut i = 0',
        '        let mut done = 0',
        '        while done < n {',
        '            out = out + new',
        '            done += 1',
        '            if i < len(s) {',
        '                let m = go_rune_len(s, i)',
        '                out = out + slice(s, i, i + m)',
        '                i += m',
        '            }',
        '        }',
        '        return out + slice(s, i, len(s))',
        '    }',
        '    if n < 0 { return replace(s, old, new) }',
        '    let mut out = ""',
        '    let mut rest = s',
        '    let mut done = 0',
        '    while done < n {',
        '        let at = index_of(rest, old)',
        '        if at < 0 { return out + rest }',
        '        out = out + slice(rest, 0, at) + new',
        '        rest = slice(rest, at + len(old), len(rest))',
        '        done += 1',
        '    }',
        '    return out + rest',
        '}',
        '',
    ],
    # Ache upper/lower fold ASCII only; Go folds all of
    # Unicode. Exit on non-ASCII rather than return a
    # half-folded string.
    "go_upper": [
        'fn go_upper(s: string) -> string {',
        '    let mut i = 0',
        '    while i < len(s) {',
        '        if byte_at(s, i) >= 128 { exit(2) }',
        '        i += 1',
        '    }',
        '    return upper(s)',
        '}',
        '',
    ],
    "go_lower": [
        'fn go_lower(s: string) -> string {',
        '    let mut i = 0',
        '    while i < len(s) {',
        '        if byte_at(s, i) >= 128 { exit(2) }',
        '        i += 1',
        '    }',
        '    return lower(s)',
        '}',
        '',
    ],
    # Go %q exactly for ASCII; non-ASCII exits rather
    # than guess Unicode printability tables.
    "go_quote": [
        'fn go_quote(s: string) -> string {',
        '    let hex = "0123456789abcdef"',
        '    let mut out = "\\""',
        '    let mut i = 0',
        '    while i < len(s) {',
        '        let c = byte_at(s, i)',
        '        if c >= 128 { exit(2) }',
        '        if c == 34 { out = out + "\\\\\\"" }',
        '        else if c == 92 { out = out + "\\\\\\\\" }',
        '        else if c == 7 { out = out + "\\\\a" }',
        '        else if c == 8 { out = out + "\\\\b" }',
        '        else if c == 12 { out = out + "\\\\f" }',
        '        else if c == 10 { out = out + "\\\\n" }',
        '        else if c == 13 { out = out + "\\\\r" }',
        '        else if c == 9 { out = out + "\\\\t" }',
        '        else if c == 11 { out = out + "\\\\v" }',
        '        else if c < 32 || c == 127 {',
        '            out = out + "\\\\x" + slice(hex, c / 16, c / 16 + 1) + slice(hex, c % 16, c % 16 + 1)',
        '        } else { out = out + chr(c) }',
        '        i += 1',
        '    }',
        '    return out + "\\""',
        '}',
        '',
    ],
    # Exact %.Nf: round-half-even on the exact binary
    # value via decimal digit-array arithmetic.
    # floor(v*scale+0.5) prints 2.675 as 2.68; Go 2.67.
    "go_fixed": [
        'fn go_fixed(x: float, places: int) -> string {',
        '    if is_nan(x) { return "NaN" }',
        '    if is_inf(x) {',
        '        if x > 0.0 { return "+Inf" }',
        '        return "-Inf"',
        '    }',
        '    let mut sign = ""',
        '    if x < 0.0 { sign = "-" }',
        '    if x == 0.0 && 1.0 / x < 0.0 { sign = "-" }',
        '    let mut v = x',
        '    if v < 0.0 { v = 0.0 - v }',
        '    let mut digs = [0]',
        '    truncate(digs, 0)',
        '    if v == 0.0 {',
        '        push(digs, 0)',
        '    } else {',
        '        let mut e = 0',
        '        while v >= 2.0 { v = v / 2.0; e += 1 }',
        '        while v < 1.0 { v = v * 2.0; e -= 1 }',
        '        let mut mf = v',
        '        let mut i = 0',
        '        while i < 52 { mf = mf * 2.0; i += 1 }',
        '        let ms = str(to_int(mf))',
        '        i = 0',
        '        while i < len(ms) {',
        '            push(digs, byte_at(ms, i) - 48)',
        '            i += 1',
        '        }',
        '        i = 0',
        '        while i < places { push(digs, 0); i += 1 }',
        '        let exp2 = e - 52',
        '        if exp2 >= 0 {',
        '            let mut step = 0',
        '            while step < exp2 {',
        '                let mut carry = 0',
        '                let mut j = len(digs) - 1',
        '                while j >= 0 {',
        '                    let cur = digs[j] * 2 + carry',
        '                    digs[j] = cur % 10',
        '                    carry = cur / 10',
        '                    j -= 1',
        '                }',
        '                if carry > 0 { insert(digs, 0, carry) }',
        '                step += 1',
        '            }',
        '        } else {',
        '            let k = 0 - exp2',
        '            let mut last = 0',
        '            let mut earlier = false',
        '            let mut step = 0',
        '            while step < k {',
        '                let mut carry = 0',
        '                let mut j = 0',
        '                while j < len(digs) {',
        '                    let cur = carry * 10 + digs[j]',
        '                    digs[j] = cur / 2',
        '                    carry = cur % 2',
        '                    j += 1',
        '                }',
        '                while len(digs) > 1 && digs[0] == 0 {',
        '                    remove_at(digs, 0)',
        '                }',
        '                if step == k - 1 {',
        '                    last = carry',
        '                } else {',
        '                    if carry == 1 { earlier = true }',
        '                }',
        '                step += 1',
        '            }',
        '            let mut roundup = false',
        '            if last == 1 && earlier { roundup = true }',
        '            if last == 1 && !earlier && digs[len(digs) - 1] % 2 == 1 { roundup = true }',
        '            if roundup {',
        '                let mut carry = 1',
        '                let mut j = len(digs) - 1',
        '                while j >= 0 && carry > 0 {',
        '                    let cur = digs[j] + carry',
        '                    digs[j] = cur % 10',
        '                    carry = cur / 10',
        '                    j -= 1',
        '                }',
        '                if carry > 0 { insert(digs, 0, carry) }',
        '            }',
        '        }',
        '    }',
        '    let mut ds = ""',
        '    let mut i = 0',
        '    while i < len(digs) {',
        '        ds = ds + chr(48 + digs[i])',
        '        i += 1',
        '    }',
        '    if places == 0 { return sign + ds }',
        '    while len(ds) <= places { ds = "0" + ds }',
        '    return sign + slice(ds, 0, len(ds) - places) + "." + slice(ds, len(ds) - places, len(ds))',
        '}',
        '',
    ],
}
# Helpers that call other helpers; expanded before emission so
# a helper is never emitted without its dependencies.
HELPER_DEPS = {
    "go_replace_n": {"go_rune_len"},
    "go_replace_all": {"go_rune_len"},
    "go_split": {"go_rune_len"},
    "go_trim_space": {"go_space_len", "go_rune_len"},
    "go_fields": {"go_space_len", "go_rune_len"},
    "go_runes_str": {"go_rune_str"},
    "go_decode_rune": {"go_rune_len"},
    "go_compare": {"go_strcmp"},
}


def zero_value(ty):
    return {"int": "0", "byte": "0", "rune": "0",
            "float": "0.0", "bool": "false",
            "string": '""', "builder": '""'}.get(ty)


class Converter:
    def __init__(self, source, name="library"):
        self.source = source
        self.name = name
        self.diags = []
        self.helpers = set()
        self.structs = {}      # name -> [(field, type)]
        self.funcs = {}        # name -> (params, ret)
        self.methods = {}      # (struct, method) -> (params, ret)
        self._method_names = {}  # (struct, method) -> Ache fn name
        self.globals = {}      # name -> type
        self.consts = {}
        self.const_exact_global = {}
        self.const_exact_local = {}
        self.const_names_local = set()
        self.imports = set()
        self.import_lines = {}
        self.used_imports = set()
        self.inits = []        # ache names of init() bodies
        self.source_names = set()
        self._ache_names = {}
        self.has_main = False
        self.tmp = 0
        self._hoist = None     # list of lines or None (refuse)
        self._no_hoist_reason = None
        self._inline_call = False
        self._in_hoist = 0
        self.loop_post = []    # stack of post-stmt emitters
        self.cur_ret = None
        self.switch_depth = 0
        # May-alias groups of slice variables, identity ->
        # frozenset of identities sharing one backing array.
        # Ache arrays grow/shrink in place, so append and
        # truncation are refused while another variable may
        # alias the target (Go would keep the alias's length).
        # Element writes stay shared, as in Go.
        self.slice_alias = {}
        self.global_slice_alias = {}
        self.externally_aliased_globals = set()
        self._scope_keepalive = []

    def diag(self, line, code, message):
        self.diags.append(Diag(line, code, message))
        raise Refuse()

    def fresh(self, prefix="go_t"):
        self.tmp += 1
        return "%s%d" % (prefix, self.tmp)

    # Hoisted lines run before the statement they belong to.
    # If an inline call was already emitted into that statement
    # (so it would run after the hoisted lines, reversing Go's
    # left-to-right evaluation), refuse instead of reordering
    # side effects. Calls whose code lands inside a hoisted
    # line are bracketed with _in_hoist and do not count.
    @property
    def hoist(self):
        return self._hoist

    @hoist.setter
    def hoist(self, value):
        self._hoist = value
        if value is not None:
            self._inline_call = False

    def add_hoist(self, line, src_line=0):
        if self._hoist is None:
            self.diag(src_line, "unsupported",
                      "this construct needs a hoisted "
                      "statement and cannot appear here (%s); "
                      "compute it in a separate statement "
                      "first" % (self._no_hoist_reason or
                                 "for example in a loop "
                                 "condition"))
        if self._inline_call:
            self.diag(src_line, "evaluation-order",
                      "a call before this construct would be "
                      "reordered after it; split the "
                      "expression into separate statements")
        self._hoist.append(line)

    # ---------- top level ----------
    def run(self):
        toks = tokenize(self.source, self.diags)
        if self.diags:
            return self._fail()
        self.source_names = {t.val for t in toks
                             if t.kind == "id"}
        struct_names = set()
        for a, b, c in zip(toks, toks[1:], toks[2:]):
            if a.val == "type" and b.kind == "id" \
                    and c.val == "struct":
                struct_names.add(b.val)
        p = Parser(toks, self.diags, struct_names)
        try:
            decls = self.parse_file(p)
            self._prepare_top_level(decls)
        except Refuse:
            return self._fail()
        lines = []
        # Structs first, then globals, then functions: Ache
        # resolves top-level names regardless of order, but this
        # order reads best.
        for d in decls:
            if d["kind"] == "structdecl":
                try:
                    lines += self.emit_struct(d)
                except Refuse:
                    pass
        for d in decls:
            if d["kind"] in ("vardecl", "constdecl"):
                try:
                    lines += self.emit_global(d)
                except Refuse:
                    pass
        self._scan_global_slice_aliases(decls)
        for d in decls:
            if d["kind"] == "funcdecl":
                try:
                    lines += self.emit_func(d)
                except Refuse:
                    pass
        for pkg in sorted(self.imports - self.used_imports):
            self.diags.append(Diag(
                self.import_lines.get(pkg, 1),
                "unused-import",
                "import %r is not used (Go rejects unused "
                "imports)" % pkg))
        if self.diags:
            return self._fail()
        if not self.has_main:
            lines += ["fn main() {"]
            lines += ["    %s()" % n for n in self.inits]
            lines += ["}", ""]
        helpers = set(self.helpers)
        changed = True
        while changed:
            changed = False
            for h in list(helpers):
                for dep in HELPER_DEPS.get(h, ()):
                    if dep not in helpers:
                        helpers.add(dep)
                        changed = True
        self.helpers = helpers
        helper_lines = []
        for h in sorted(self.helpers):
            helper_lines += self._helper_lines(h)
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

    def _helper_lines(self, h):
        return HELPERS[h]

    def parse_file(self, p):
        p.skip_semis()
        t = p.peek()
        if t.val != "package":
            self.diag(t.line, "syntax",
                      "a Go file starts with a package clause")
        p.next()
        pkg = p.next()
        if pkg.kind != "id":
            self.diag(pkg.line, "syntax", "bad package name")
        decls = []
        p.skip_semis()
        while p.peek().kind != "eof":
            t = p.peek()
            try:
                if t.val == "import":
                    self.parse_imports(p)
                elif t.val == "type":
                    decls += self.parse_type_decl(p)
                elif t.val == "func":
                    decls.append(self.parse_func_decl(p))
                elif t.val in ("var", "const"):
                    kw = t.val
                    ds = p.parse_var_decl(top=True)
                    decls.append(node(kw + "decl", t.line,
                                      decls=ds))
                else:
                    self.diag(t.line, "unsupported",
                              "top-level %r is not converted"
                              % (t.val,))
            except Refuse:
                # Resync at the next top-level keyword.
                while p.peek().kind != "eof" and p.peek().val not in (
                        "import", "type", "func", "var", "const"):
                    p.next()
                if self.diags and len(self.diags) > 20:
                    break
            p.skip_semis()
        return decls

    def parse_imports(self, p):
        p.expect("import")
        specs = []
        if p.accept("("):
            p.skip_semis()
            while not p.at(")"):
                specs.append(self.parse_import_spec(p))
                p.skip_semis()
            p.expect(")")
        else:
            specs.append(self.parse_import_spec(p))
        for alias, path, line in specs:
            # Exact paths only: "example.com/fmt" is some other
            # package that happens to share the name, and
            # converting its calls as stdlib fmt would be a
            # silent mistranslation.
            if path not in SUPPORTED_IMPORTS:
                self.diag(line, "unsupported-import",
                          "import %r is not converted; supported: "
                          "fmt, strings, strconv, sort, math"
                          % path)
            if alias and alias != path:
                self.diag(line, "unsupported-import",
                          "import aliases are not converted")
            if path in self.imports:
                self.diag(line, "unsupported-import",
                          "duplicate import %r" % path)
            self.imports.add(path)
            self.import_lines[path] = line

    def parse_import_spec(self, p):
        alias = None
        t = p.peek()
        if t.kind == "id":
            alias = p.next().val
            if alias in ("_", "."):
                self.diag(t.line, "unsupported-import",
                          "blank/dot imports are not converted")
        s = p.next()
        if s.kind != "str":
            self.diag(s.line, "syntax", "bad import path")
        return alias, s.val, s.line

    def parse_type_decl(self, p):
        p.expect("type")
        decls = []
        if p.accept("("):
            p.skip_semis()
            while not p.at(")"):
                decls.append(self.parse_one_type(p))
                p.skip_semis()
            p.expect(")")
        else:
            decls.append(self.parse_one_type(p))
        return decls

    def parse_one_type(self, p):
        name_tok = p.next()
        if name_tok.kind != "id":
            self.diag(name_tok.line, "syntax", "bad type name")
        name = name_tok.val
        if p.at("["):
            self.diag(name_tok.line, "unsupported",
                      "generics are not converted")
        p.accept("=")  # alias to struct still declares the struct
        if p.at("struct"):
            p.next()
            p.expect("{")
            fields = []
            p.skip_semis()
            while not p.at("}"):
                ft = p.peek()
                if ft.kind == "str":
                    self.diag(ft.line, "unsupported",
                              "struct tags are not converted")
                names = []
                while True:
                    nt = p.next()
                    if nt.kind != "id":
                        self.diag(nt.line, "syntax",
                                  "bad field name")
                    names.append(nt.val)
                    if not p.accept(","):
                        break
                if p.peek().kind == "semi" or p.at("}"):
                    self.diag(ft.line, "unsupported",
                              "embedded struct fields are not "
                              "converted")
                fty = p.parse_type()
                if p.peek().kind == "str":
                    self.diag(p.peek().line, "unsupported",
                              "struct tags are not converted")
                for nm in names:
                    fields.append((nm, fty))
                p.skip_semis()
            p.expect("}")
            self.structs[name] = fields
            return node("structdecl", name_tok.line, name=name,
                        fields=fields)
        self.diag(name_tok.line, "unsupported-type",
                  "defined non-struct type %s is not converted; "
                  "use the underlying type" % name)

    def parse_func_decl(self, p):
        t = p.expect("func")
        receiver = None
        if p.at("("):
            # Could be a method receiver: (r Rect) or (*Rect).
            save = p.i
            p.next()
            if p.at("*"):
                self.diag(t.line, "unsupported",
                          "pointer receivers are not converted")
            rt = p.peek()
            if rt.kind == "id" and p.peek(1).kind == "id" \
                    and p.peek(2).val == ")":
                rname = p.next().val
                rtype = p.next().val
                p.expect(")")
                receiver = (rname, rtype)
            else:
                p.i = save
        name_tok = p.next()
        if name_tok.kind != "id":
            self.diag(name_tok.line, "syntax", "bad function name")
        name = name_tok.val
        if p.at("["):
            self.diag(t.line, "unsupported",
                      "generics are not converted")
        p.expect("(")
        params = p.parse_params()
        ret = p.parse_results()
        if not p.at("{"):
            self.diag(t.line, "unsupported",
                      "functions without a body are not converted")
        body = p.parse_block()
        d = node("funcdecl", t.line, name=name, params=params,
                 ret=ret, body=body, receiver=receiver,
                 init_name=None)
        if receiver:
            if (receiver[1], name) in self.methods:
                self.diag(t.line, "unsupported",
                          "duplicate method %s.%s"
                          % (receiver[1], name))
            self.methods[(receiver[1], name)] = (params, ret)
        elif name == "init":
            # Go runs every init() before main, in declaration
            # order, and forbids calling it explicitly. Rename
            # each body and call them at the top of main.
            if params or ret is not None:
                self.diag(t.line, "syntax",
                          "func init must take no arguments "
                          "and return nothing")
            d["init_name"] = "go_init_%d" % (len(self.inits) + 1)
            self.inits.append(d["init_name"])
        else:
            if name in self.funcs:
                self.diag(t.line, "unsupported",
                          "duplicate function %s" % name)
            self.funcs[name] = (params, ret)
            if name == "main":
                self.has_main = True
        return d

    # ---------- emission: declarations ----------
    def ache_name(self, name):
        # Locals/params/globals colliding with Ache builtins are
        # renamed, not refused: the rename is internal. The
        # rename must not land on another name the program
        # already uses (len -> len_v while a len_v exists would
        # merge two variables), so keep suffixing until free.
        if name in self._ache_names:
            return self._ache_names[name]
        out = name
        if name in RESERVED or name.startswith("go_"):
            out = name + "_v"
            while out in self.source_names or out in RESERVED:
                out += "_v"
        self._ache_names[name] = out
        return out

    def check_name(self, name, line):
        if name in RESERVED or name.startswith("go_"):
            self.diag(line, "reserved-name",
                      "name %r collides with an Ache builtin or "
                      "converter helper; rename it" % name)

    def ache_type(self, ty, line, boundary=False):
        if ty in ("byte", "rune"):
            return "int"
        if ty in ("int", "float", "bool", "string"):
            return ty
        if ty.startswith("struct:"):
            name = ty[7:]
            if name not in self.structs:
                self.diag(line, "unknown-type",
                          "unknown struct type %s" % name)
            return name
        if boundary == "param" and ty in ("[]int", "[]string"):
            return "[%s]" % ty[2:]
        if boundary:
            self.diag(line, "container-boundary",
                      "%s cannot cross a function boundary in "
                      "this converter; only read-only "
                      "[]int/[]string parameters do" % ty)
        self.diag(line, "unsupported-type",
                  "type %s is not converted here" % ty)

    def _prepare_top_level(self, decls):
        """Check package-level name collisions and pick the
        Ache function name for every method.

        A method S.Get mangles to S_Get, which can collide
        with a package-level func or variable S_Get, with
        another method (A_B.C vs A.B_C), or with a local
        variable that would shadow the emitted function at
        a call site. Rename the method's emitted name until
        it is free; the rename is internal and call sites
        use the same mapping. Duplicate package-level names
        across kinds (type vs func vs var) are a Go compile
        error and are refused here instead of emitting two
        Ache declarations with one name."""
        seen = {}
        for d in decls:
            entries = []
            if d["kind"] == "structdecl":
                entries = [(d["name"], d["line"])]
            elif d["kind"] in ("vardecl", "constdecl"):
                for decl in d["decls"]:
                    entries += [(name, decl["line"])
                                for name in decl["names"]
                                if name != "_"]
            elif d["kind"] == "funcdecl" \
                    and not d["receiver"] \
                    and not d.get("init_name"):
                entries = [(d["name"], d["line"])]
            for name, line in entries:
                if name in seen:
                    self.diag(line, "syntax",
                              "%s redeclared at package level"
                              % name)
                seen[name] = line
        taken = set(seen) | RESERVED | set(HELPERS) \
            | set(self.inits) | {"main"}
        # Globals renamed for Ache builtins occupy their
        # renamed name too.
        for name in seen:
            taken.add(self.ache_name(name))
        for d in decls:
            if d["kind"] != "funcdecl" or not d["receiver"]:
                continue
            rtype = d["receiver"][1]
            cand = "%s_%s" % (rtype, d["name"])
            while cand in taken or cand in self.source_names:
                cand += "_m"
            self._method_names[(rtype, d["name"])] = cand
            taken.add(cand)

    def _method_name(self, rtype, name):
        return self._method_names.get(
            (rtype, name), "%s_%s" % (rtype, name))

    def emit_struct(self, d):
        self.check_name(d["name"], d["line"])
        lines = ["struct %s {" % d["name"]]
        for i, (fname, fty) in enumerate(d["fields"]):
            at = self.ache_type(fty, d["line"], boundary=True)
            comma = "," if i < len(d["fields"]) - 1 else ""
            lines.append("    %s: %s%s" % (fname, at, comma))
        lines += ["}", ""]
        return lines

    def emit_global(self, d):
        lines = []
        for decl in d["decls"]:
            env = [dict(self.globals)]
            names, exprs = decl["names"], decl["exprs"]
            if exprs and len(exprs) != len(names):
                self.diag(decl["line"], "syntax",
                          "assignment count mismatch")
            if decl["type"] == "builder":
                self.used_imports.add("strings")
            self._check_multi_reentrant(exprs, env,
                                        decl["line"])
            self.hoist = []
            codes = [self.expr(e, env) for e in exprs]
            if self.hoist:
                self.diag(decl["line"], "unsupported",
                          "global initializer needs a "
                          "statement; move it into init code "
                          "in main")
            self.hoist = None
            exacts = [self._decl_const_exact(
                e, decl["type"], env) for e in exprs] \
                if d["kind"] == "constdecl" else []
            if len(names) > 1:
                temp_lines, codes = self._multi_temps(
                    codes, exprs, "")
                lines += temp_lines
            alias_pairs = []
            for idx, name in enumerate(names):
                ty = decl["type"]
                expr = exprs[idx] if idx < len(exprs) else None
                if d["kind"] == "constdecl":
                    if expr is None or not self.is_const_expr(
                            expr, env):
                        self.diag(decl["line"], "unsupported",
                                  "const initializer must be "
                                  "a constant expression")
                if expr is not None:
                    code, ety = codes[idx]
                    if ty is not None:
                        code, ety = self.adapt_value(
                            expr, code, ety, ty,
                            decl["line"], env)
                    ty = ty or ety
                    if name == "_":
                        if len(names) == 1:
                            tmp = self.fresh()
                            lines.append("let %s = %s"
                                         % (tmp, code))
                        continue
                else:
                    if name == "_":
                        continue
                    if ty == "[]string":
                        self.diag(decl["line"],
                                  "unsupported-type",
                                  "a package-level []string "
                                  "zero value is not converted "
                                  "(Ache [] is an int array); "
                                  "initialize it in init or "
                                  "main")
                    if ty == "map[string]int":
                        self.diag(decl["line"], "unsupported",
                                  "a nil map declaration is not "
                                  "converted (writing to it "
                                  "panics in Go); initialize "
                                  "with make(map[string]int) or "
                                  "a map literal")
                    code = self.zero_code(ty, decl["line"])
                if ty is None:
                    self.diag(decl["line"], "ambiguous-type",
                              "cannot infer the type of %s"
                              % name)
                if expr is not None and decl["type"] is None:
                    self._check_default_const(
                        expr, env, decl["line"])
                if name in self.globals:
                    self.diag(decl["line"], "syntax",
                              "%s redeclared at package level"
                              % name)
                self.globals[name] = ty
                if ty.startswith("[]") and \
                        d["kind"] != "constdecl":
                    source = None
                    if expr is not None and \
                            expr["kind"] == "ident" and \
                            expr["name"] in env[0]:
                        source = ("global", expr["name"])
                    alias_pairs.append(
                        (("global", name), source))
                if d["kind"] == "constdecl":
                    self.consts[name] = ty
                    self._register_const(
                        env, name,
                        exacts[idx] if idx < len(exacts)
                        else None, global_=True)
                    lines.append("let %s = %s"
                                 % (self.ache_name(name), code))
                else:
                    lines.append("let mut %s = %s"
                                 % (self.ache_name(name),
                                    self.bind_code(expr, code,
                                                   ty)))
            self.slice_alias = dict(self.global_slice_alias)
            self._slice_rebind(alias_pairs)
            self.global_slice_alias = dict(self.slice_alias)
        lines.append("")
        return lines

    def zero_code(self, ty, line):
        if ty is None:
            self.diag(line, "ambiguous-type",
                      "a type is required here")
        z = zero_value(ty)
        if z is not None:
            return z
        if ty.startswith("[]"):
            # Caller contexts that push strings need a seeded
            # array; zero_code alone cannot truncate. Decl
            # emission special-cases this below.
            return "[]"
        if ty.startswith("map["):
            if ty != "map[string]int":
                self.diag(line, "unsupported-type",
                          "only map[string]int is converted, "
                          "not %s" % ty)
            return "map_new()"
        if ty.startswith("struct:"):
            name = ty[7:]
            if name not in self.structs:
                self.diag(line, "unknown-type",
                          "unknown struct type %s" % name)
            args = ", ".join(self.zero_code(ft, line)
                             for _, ft in self.structs[name])
            return "%s(%s)" % (name, args)
        self.diag(line, "unsupported-type",
                  "type %s is not converted" % ty)

    def emit_func(self, d):
        self.slice_alias = dict(self.global_slice_alias)
        receiver = d["receiver"]
        if receiver:
            rname, rtype = receiver
            if rtype not in self.structs:
                self.diag(d["line"], "unknown-type",
                          "method on unknown type %s" % rtype)
            fname = self._method_name(rtype, d["name"])
            params = [(rname, "struct:" + rtype)] + d["params"]
        elif d.get("init_name"):
            fname = d["init_name"]
            params = d["params"]
        else:
            fname = d["name"]
            params = d["params"]
            self.check_name(fname, d["line"]) \
                if fname != "main" else None
        if fname == "main" and (params or d["ret"]):
            self.diag(d["line"], "unsupported",
                      "func main must take no arguments and "
                      "return nothing")
        sig = []
        env = [dict(self.globals), {}]
        for pname, pty in params:
            at = self.ache_type(pty, d["line"], boundary="param")
            sig.append("%s: %s" % (self.ache_name(pname), at))
            env[1][pname] = pty
        ret = d["ret"]
        if ret is not None:
            rat = self.ache_type(ret, d["line"], boundary=True)
            header = "fn %s(%s) -> %s {" % (fname,
                                            ", ".join(sig), rat)
        else:
            header = "fn %s(%s) {" % (fname, ", ".join(sig))
        self.cur_ret = ret
        # Parameters are immutable in Ache: shadow any that the
        # body assigns to.
        assigned = set()
        self._collect_assigned(d["body"], assigned)
        slice_params = {p for p, t in params
                        if t in ("[]int", "[]string")}
        if slice_params:
            def walk(x):
                if isinstance(x, list):
                    for y in x: walk(y)
                    return
                if not isinstance(x, dict):
                    return
                k = x.get("kind")
                line = x.get("line", d["line"])
                def base_name(node):
                    while isinstance(node, dict) and node.get(
                            "kind") in ("selector", "index"):
                        node = node["expr"]
                    return node.get("name") if isinstance(
                        node, dict) and node.get(
                        "kind") == "ident" else None
                if k in ("assign", "compound", "incdec"):
                    lhss = x.get("lhs") or []
                    if isinstance(lhss, dict): lhss = [lhss]
                    for lhs in lhss:
                        if base_name(lhs) in slice_params:
                            self.diag(line, "container-boundary",
                                      "slice parameter %r is "
                                      "read-only; Go mutation "
                                      "would be visible to the "
                                      "caller" % base_name(lhs))
                    # alias binding ys = xs / ys := xs
                    for rhs in x.get("rhs") or []:
                        if isinstance(rhs, dict) and rhs.get(
                                "kind") == "ident" and rhs.get(
                                "name") in slice_params:
                            self.diag(line, "container-boundary",
                                      "aliasing read-only slice "
                                      "parameter %r is not "
                                      "converted" % rhs["name"])
                if k == "shortdecl":
                    for rhs in x.get("rhs") or []:
                        if isinstance(rhs, dict) and rhs.get(
                                "kind") == "ident" and rhs.get(
                                "name") in slice_params:
                            self.diag(line, "container-boundary",
                                      "aliasing read-only slice "
                                      "parameter %r is not "
                                      "converted" % rhs["name"])
                if k == "call":
                    f = x.get("func") or {}
                    fname = f.get("name")
                    if fname in ("append", "copy", "clear") and \
                            x.get("args") and isinstance(
                            x["args"][0], dict) and x["args"][0].get(
                            "kind") == "ident" and x["args"][0].get(
                            "name") in slice_params:
                        self.diag(line, "container-boundary",
                                  "%s on read-only slice "
                                  "parameter %r is not converted"
                                  % (fname, x["args"][0]["name"]))
                    if f.get("kind") == "selector" and \
                            (f.get("expr") or {}).get("name") == "sort" \
                            and x.get("args") and isinstance(
                            x["args"][0], dict) and x["args"][0].get(
                            "name") in slice_params:
                        self.diag(line, "container-boundary",
                                  "sorting read-only slice "
                                  "parameter is not converted")
                if k == "return":
                    for rhs in x.get("values") or x.get("rhs") or []:
                        if isinstance(rhs, dict) and rhs.get(
                                "name") in slice_params:
                            self.diag(line, "container-boundary",
                                      "returning a slice parameter "
                                      "is not converted")
                for v in x.values(): walk(v)
            walk(d["body"])
        body_lines = []
        if fname == "main" and not receiver:
            body_lines += ["    %s()" % n for n in self.inits]
        for pname, pty in params:
            if pname in assigned:
                body_lines.append("    let mut %s = %s"
                                  % (self.ache_name(pname),
                                     self.ache_name(pname)))
        body_lines += self.block(d["body"], env, 1)
        self.cur_ret = None
        return [header] + body_lines + ["}", ""]

    def _collect_assigned(self, stmts, out):
        # Walk every nested statement/expression shape: a
        # parameter assigned anywhere (for post, range assign
        # form, field write) needs a mutable shadow.
        def walk(x):
            if isinstance(x, list):
                for y in x:
                    walk(y)
                return
            if not isinstance(x, dict):
                return
            k = x.get("kind")
            if k == "assign":
                for lhs in x.get("lhs", []):
                    base = lhs
                    while base.get("kind") in ("selector",
                                               "index"):
                        base = base["expr"]
                    if base.get("kind") == "ident":
                        out.add(base["name"])
            elif k in ("compound", "incdec"):
                base = x.get("lhs") or {}
                while base.get("kind") in ("selector", "index"):
                    base = base["expr"]
                if base.get("kind") == "ident":
                    out.add(base["name"])
            elif k == "range" and not x.get("declare", True):
                for v in x.get("vars", []):
                    out.add(v["name"])
            for v in x.values():
                walk(v)
        walk(stmts)

    # ---------- emission: statements ----------
    def lookup(self, env, name):
        for scope in reversed(env):
            if name in scope:
                return scope[name]
        return None

    # ----- slice may-alias tracking -----
    def _var_id(self, env, name):
        for idx in range(len(env) - 1, -1, -1):
            if name in env[idx]:
                if idx == 0:
                    return ("global", name)
                # Keep the scope dict alive so its id cannot
                # be recycled for a later scope.
                self._scope_keepalive.append(env[idx])
                return (id(env[idx]), name)
        return None

    def _new_var_id(self, env, name):
        self._scope_keepalive.append(env[-1])
        return (id(env[-1]), name)

    def _slice_rebind(self, pairs):
        """Simultaneous rebind: [(target_id, source_id|None)].
        A target bound from an identifier joins that
        identifier's group; any other binding is fresh."""
        if not pairs:
            return
        targets = {t for t, _ in pairs}
        old = self.slice_alias
        state = {}
        for var, group in old.items():
            if var not in targets:
                state[var] = group - targets
        for target, source in pairs:
            if source is not None:
                base = set(old.get(source, {source}))
            else:
                base = {target}
            group = (base - targets) | {target}
            for var in list(state):
                if state[var] & group:
                    group |= state.pop(var)
            frozen = frozenset(group)
            for var in group:
                state[var] = frozen
        self.slice_alias = state

    def _check_slice_alias(self, env, name, line, what):
        var = self._var_id(env, name)
        if var is None:
            return
        if var[0] == "global" and \
                name in self.externally_aliased_globals:
            self.diag(line, "unsupported",
                      "%s %s is not converted: another "
                      "variable aliases it somewhere in the "
                      "program (backing-array aliasing); "
                      "element writes still convert"
                      % (what, name))
        visible = {id(scope) for scope in env}
        for other in self.slice_alias.get(var, {var}):
            if other != var and (other[0] == "global"
                                 or other[0] in visible):
                self.diag(line, "unsupported",
                          "%s %s while %s aliases it is not "
                          "converted (backing-array aliasing: "
                          "the alias would keep its old length "
                          "in Go); element writes still convert"
                          % (what, name, other[1]))

    def _merge_slice_alias(self, *states):
        parent = {}

        def find(x):
            parent.setdefault(x, x)
            while parent[x] != x:
                parent[x] = parent[parent[x]]
                x = parent[x]
            return x

        for state in states:
            for var, group in state.items():
                for other in group:
                    parent[find(var)] = find(other)
        comps = {}
        for var in parent:
            comps.setdefault(find(var), set()).add(var)
        self.slice_alias = {
            var: frozenset(comps[find(var)]) for var in parent}

    def _loop_alias_preunion(self, env, *bodies):
        """Union alias pairs assigned inside a loop body
        before emitting it: on the second iteration an
        append above the assignment already sees the alias
        the previous iteration created. Only assignments to
        variables declared outside the loop count; a fresh
        declaration inside is a new variable each time."""
        pairs = []

        def walk(x):
            if isinstance(x, list):
                for y in x:
                    walk(y)
                return
            if not isinstance(x, dict):
                return
            if x.get("kind") == "assign":
                for lhs, rhs in zip(x.get("lhs", []),
                                    x.get("rhs", [])):
                    if lhs.get("kind") == "ident" and \
                            rhs.get("kind") == "ident" and \
                            lhs["name"] != "_" and \
                            rhs["name"] != "_":
                        lty = self.lookup(env, lhs["name"])
                        rty = self.lookup(env, rhs["name"])
                        if lty and lty.startswith("[]") and \
                                rty and rty.startswith("[]"):
                            pairs.append(
                                (self._var_id(env, lhs["name"]),
                                 self._var_id(env, rhs["name"])))
            for v in x.values():
                walk(v)

        for body in bodies:
            walk(body)
        for target, source in pairs:
            if target is None or source is None:
                continue
            group = set(self.slice_alias.get(target, {target}))
            group |= self.slice_alias.get(source, {source})
            frozen = frozenset(group)
            for var in group:
                self.slice_alias[var] = frozen

    def _scan_global_slice_aliases(self, decls):
        """Mark package-level slices aliased anywhere: a
        local alias in one function makes an append to the
        global in another function (called while the alias
        is live) change the alias's length in Ache only."""
        def note(lhs_name, rhs_name):
            for name in (lhs_name, rhs_name):
                ty = self.globals.get(name)
                if ty and ty.startswith("[]"):
                    self.externally_aliased_globals.add(name)

        def walk(x):
            if isinstance(x, list):
                for y in x:
                    walk(y)
                return
            if not isinstance(x, dict):
                return
            if x.get("kind") in ("assign", "shortdecl"):
                for lhs, rhs in zip(x.get("lhs", []),
                                    x.get("rhs", [])):
                    if lhs.get("kind") == "ident" and \
                            rhs.get("kind") == "ident" and \
                            lhs["name"] != "_" and \
                            rhs["name"] != "_":
                        note(lhs["name"], rhs["name"])
            elif "names" in x and "exprs" in x:
                for name, expr in zip(x["names"], x["exprs"]):
                    if name != "_" and \
                            expr.get("kind") == "ident":
                        note(name, expr["name"])
            for v in x.values():
                walk(v)

        walk(decls)

    def block(self, stmts, env, indent):
        env.append({})
        lines = []
        for s in stmts:
            try:
                lines += self.stmt(s, env, indent)
            except Refuse:
                pass
        env.pop()
        return lines

    def stmt(self, s, env, indent):
        pad = "    " * indent
        k = s["kind"]
        if k == "block":
            # Ache has no bare blocks; an if-true wrapper gives
            # the block its own scope so declarations inside
            # cannot leak or clobber outer names.
            return [pad + "if true {"] \
                + self.block(s["body"], env, indent + 1) \
                + [pad + "}"]
        if k == "decl":
            lines = []
            for decl in s["decls"]:
                lines += self.decl_stmt(decl, s["const"], env,
                                        indent)
            return lines
        if k == "shortdecl":
            return self.shortdecl(s, env, indent)
        if k == "assign":
            return self.assign(s, env, indent)
        if k == "compound":
            return self.compound(s, env, indent)
        if k == "incdec":
            return self.incdec(s, env, indent)
        if k == "exprstmt":
            return self.expr_stmt(s, env, indent)
        if k == "return":
            return self.return_stmt(s, env, indent)
        if k == "if":
            return self.if_stmt(s, env, indent)
        if k == "for":
            return self.for_stmt(s, env, indent)
        if k == "range":
            return self.range_stmt(s, env, indent)
        if k == "switch":
            return self.switch_stmt(s, env, indent)
        if k == "break":
            if self.switch_depth > 0:
                self.diag(s["line"], "unsupported",
                          "break inside a switch is not "
                          "converted (it would break the "
                          "enclosing loop in Ache)")
            return [pad + "break"]
        if k == "continue":
            lines = []
            if self.loop_post and self.loop_post[-1]:
                lines += self.loop_post[-1](env, indent)
            lines.append(pad + "continue")
            return lines
        self.diag(s["line"], "unsupported",
                  "statement %s is not converted" % k)

    # ----- exact constant evaluation -----
    # A numeric constant value is (Fraction, kind, typed,
    # neg_zero): kind is int/rune/float, typed is None for an
    # untyped constant or its Go type for a typed one. Go
    # evaluates untyped constant arithmetic at arbitrary
    # precision (1.0/3.0 is not 0, 0.1+0.2 == 0.3), so folding
    # through int64/float64 would silently change values.
    # An invalid constant operation is ("invalid", code, msg).
    _INT_RANGES = {"byte": (0, 255),
                   "rune": (-2147483648, 2147483647),
                   "int": (-9223372036854775808,
                           9223372036854775807)}

    def _exact_invalid(self, code, message):
        return ("invalid", code, message)

    def _exact_ok(self, x):
        return x is not None and isinstance(x[0], Fraction)

    def _exact_sized(self, frac, kind, typed, neg_zero=False):
        if frac.numerator.bit_length() > 262144 or \
                frac.denominator.bit_length() > 262144:
            return self._exact_invalid(
                "unsupported",
                "constant is too large to evaluate exactly")
        return (frac, kind, typed, bool(neg_zero and frac == 0))

    def _const_record(self, env, name):
        """Exact value of a const name, or None. The innermost
        scope containing the name decides: a variable there
        shadows any outer/global const."""
        if env is not None:
            for scope in reversed(env[1:]):
                if name in scope:
                    return self.const_exact_local.get(
                        (id(scope), name))
        return self.const_exact_global.get(name)

    def _is_const_name(self, env, name):
        if env is not None:
            for scope in reversed(env[1:]):
                if name in scope:
                    return (id(scope), name) in \
                        self.const_names_local
        return name in self.consts

    def _register_const(self, env, name, exact, global_):
        if global_:
            if exact is not None:
                self.const_exact_global[name] = exact
            return
        scope = env[-1]
        self._scope_keepalive.append(scope)
        self.const_names_local.add((id(scope), name))
        if exact is not None:
            self.const_exact_local[(id(scope), name)] = exact

    def _round_float(self, frac, neg_zero=False):
        try:
            v = float(frac)
        except OverflowError:
            return None
        if v in (float("inf"), float("-inf")):
            return None
        return Fraction(v), (neg_zero and v == 0)

    def _typed_exact(self, exact, ty, truncate=False):
        """exact converted to typed const ty, or invalid.
        Assignment/operand conversion rejects a fractional
        constant; an explicit conversion truncates toward
        zero, as Go does (int(-0.5) == 0)."""
        frac, kind, typed, neg_zero = exact
        if ty == "float":
            got = self._round_float(frac, neg_zero)
            if got is None:
                return self._exact_invalid(
                    "const-overflow",
                    "constant overflows float64")
            return (got[0], "float", "float", got[1])
        if ty in INTLIKE:
            lo, hi = self._INT_RANGES[ty]
            if frac.denominator != 1:
                if not truncate:
                    return self._exact_invalid(
                        "type-mismatch",
                        "constant is truncated to integer")
                frac = Fraction(int(frac))
            if not lo <= frac <= hi:
                return self._exact_invalid(
                    "const-overflow",
                    "constant overflows %s" % ty)
            return (frac, ty, ty, False)
        return self._exact_invalid(
            "type-mismatch", "constant cannot be %s" % ty)

    def _num_exact(self, e):
        text = e["text"].replace("_", "")
        low = text.lower()
        try:
            if low.startswith("0x"):
                return self._exact_sized(
                    Fraction(int(text, 16)), "int", None)
            if low.startswith("0b"):
                return self._exact_sized(
                    Fraction(int(text, 2)), "int", None)
            if low.startswith("0o"):
                return self._exact_sized(
                    Fraction(int(text, 8)), "int", None)
            if any(c in text for c in ".eE"):
                mant, exp = text, 0
                for sep in ("e", "E"):
                    if sep in text:
                        mant, _, exps = text.partition(sep)
                        if len(exps.lstrip("+-")) > 6:
                            return self._exact_invalid(
                                "unsupported",
                                "constant exponent is too large "
                                "to evaluate exactly")
                        exp = int(exps)
                        break
                whole, _, fracpart = mant.partition(".")
                digits = (whole or "0") + fracpart
                scale = exp - len(fracpart)
                if abs(scale) > 70000 or len(digits) > 70000:
                    return self._exact_invalid(
                        "unsupported",
                        "constant is too large to evaluate "
                        "exactly")
                value = Fraction(int(digits))
                if scale >= 0:
                    value *= 10 ** scale
                else:
                    value /= 10 ** (-scale)
                return self._exact_sized(value, "float", None)
            if len(text) > 1 and text[0] == "0":
                if any(c in text for c in "89"):
                    return self._exact_invalid(
                        "syntax",
                        "invalid octal literal %s" % text)
                return self._exact_sized(
                    Fraction(int(text, 8)), "int", None)
            return self._exact_sized(
                Fraction(int(text)), "int", None)
        except ValueError:
            return self._exact_invalid(
                "unsupported",
                "constant is too large to evaluate exactly")

    def const_exact(self, e, env=None):
        """Exact numeric constant value of e, None if e is not
        a numeric constant, or an invalid marker if it is a
        constant operation Go rejects."""
        if e is None:
            return None
        k = e["kind"]
        if k == "num":
            return self._num_exact(e)
        if k == "rune":
            return (Fraction(e["code"]), "rune", None, False)
        if k == "ident":
            return self._const_record(env, e["name"])
        if k == "selector":
            base = e["expr"]
            if base["kind"] == "ident" and \
                    base["name"] == "math" and \
                    (env is None or
                     self.lookup(env, "math") is None):
                # math.Pi / math.E are untyped constants.
                if e["name"] in ("Pi", "E"):
                    if "math" not in self.imports:
                        return self._exact_invalid(
                            "unsupported-import",
                            "math is used but not imported")
                    self.used_imports.add("math")
                if e["name"] == "Pi":
                    return self._num_exact(
                        {"text": "3.141592653589793238462643"
                                 "383279502884197169399375105"
                                 "82097494459"})
                if e["name"] == "E":
                    return self._num_exact(
                        {"text": "2.718281828459045235360287"
                                 "471352662497757247093699959"
                                 "57496696763"})
            return None
        if k == "unary":
            x = self.const_exact(e["expr"], env)
            if x is None or x[0] == "compare":
                return None
            if not self._exact_ok(x):
                return x
            frac, kind, typed, neg_zero = x
            if e["op"] == "+":
                return x
            if e["op"] == "-":
                return self._exact_sized(
                    -frac, kind, typed,
                    frac == 0 and not neg_zero)
            if e["op"] == "^":
                if kind == "float":
                    return self._exact_invalid(
                        "type-mismatch",
                        "^ complement needs an integer")
                result = self._exact_sized(
                    Fraction(~int(frac)), kind, typed)
                if typed in INTLIKE and self._exact_ok(result):
                    return self._typed_exact(result, typed)
                return result
            return None
        if k == "call":
            f = e["func"]
            if f["kind"] != "ident" or len(e["args"]) != 1 or \
                    e.get("spread"):
                return None
            name = f["name"]
            if name not in ("int", "int64", "byte", "rune",
                            "float64"):
                return None
            if env is not None and \
                    self.lookup(env, name) is not None:
                return None
            if name in self.funcs:
                return None
            x = self.const_exact(e["args"][0], env)
            if x is None or x[0] == "compare":
                return None
            if not self._exact_ok(x):
                return x
            want = {"int64": "int", "float64": "float"}.get(
                name, name)
            return self._typed_exact(x, want, truncate=True)
        if k == "binary":
            return self._binary_exact(e, env)
        return None

    def _binary_exact(self, e, env):
        op = e["op"]
        if op in ("&&", "||"):
            return None
        left = self.const_exact(e["left"], env)
        right = self.const_exact(e["right"], env)
        if left is None or right is None:
            # A shift count that is a bad constant is a
            # compile error even when the left side is not.
            if op in ("<<", ">>") and right is not None and \
                    not self._exact_ok(right):
                return right
            return None
        if left[0] == "compare" or right[0] == "compare":
            return None
        if not self._exact_ok(left):
            return left
        if not self._exact_ok(right):
            return right
        lf, lk, lt, lnz = left
        rf, rk, rt, rnz = right
        if op in ("<<", ">>"):
            if rf.denominator != 1 or rf < 0:
                return self._exact_invalid(
                    "syntax", "shift count must be a "
                    "non-negative integer constant")
            if rf > 262144:
                return self._exact_invalid(
                    "unsupported",
                    "shift count is too large to evaluate "
                    "exactly")
            if lk == "float":
                return self._exact_invalid(
                    "type-mismatch",
                    "shift of a floating-point constant")
            n = int(rf)
            value = int(lf) << n if op == "<<" else int(lf) >> n
            result = self._exact_sized(
                Fraction(value), lk, lt)
            if lt in INTLIKE and self._exact_ok(result):
                return self._typed_exact(result, lt)
            return result
        # Resolve typed/untyped mixing as Go does: an untyped
        # operand converts to the typed operand's type first.
        typed = lt or rt
        if lt and rt and lt != rt:
            return self._exact_invalid(
                "type-mismatch",
                "mismatched types %s and %s" % (lt, rt))
        if typed is not None:
            conv = []
            for x in (left, right):
                if x[2] is None:
                    x = self._typed_exact(x, typed)
                    if not self._exact_ok(x):
                        return x
                conv.append(x)
            (lf, lk, lt, lnz), (rf, rk, rt, rnz) = conv
            kind = typed
        elif lk == "float" or rk == "float":
            kind = "float"
        elif lk == "rune" or rk == "rune":
            kind = "rune"
        else:
            kind = "int"
        if op in ("==", "!=", "<", "<=", ">", ">="):
            return ("compare", op, lf, rf)
        if op in ("%", "&", "|", "^", "&^") and kind == "float":
            return self._exact_invalid(
                "type-mismatch",
                "operator %s needs integer operands" % op)
        neg_zero = False
        if op == "+":
            value = lf + rf
            neg_zero = lnz and rnz
        elif op == "-":
            value = lf - rf
            neg_zero = lnz and rf == 0 and not rnz
        elif op == "*":
            value = lf * rf
            neg_zero = lnz != rnz
        elif op == "/":
            if rf == 0:
                return self._exact_invalid(
                    "syntax", "division by constant zero")
            if kind == "float":
                value = lf / rf
                neg_zero = lnz != rnz
            else:
                q = abs(int(lf)) // abs(int(rf))
                value = Fraction(
                    q if (lf < 0) == (rf < 0) else -q)
        elif op == "%":
            if rf == 0:
                return self._exact_invalid(
                    "syntax", "division by constant zero")
            q = abs(int(lf)) // abs(int(rf))
            q = q if (lf < 0) == (rf < 0) else -q
            value = Fraction(int(lf) - q * int(rf))
        elif op == "&":
            value = Fraction(int(lf) & int(rf))
        elif op == "|":
            value = Fraction(int(lf) | int(rf))
        elif op == "^":
            value = Fraction(int(lf) ^ int(rf))
        elif op == "&^":
            value = Fraction(int(lf) & ~int(rf))
        else:
            return None
        result = self._exact_sized(value, kind, typed,
                                   neg_zero)
        if typed is not None and self._exact_ok(result):
            # Typed constant arithmetic rounds (float) or
            # range-checks (int) at the typed width.
            return self._typed_exact(result, typed)
        return result

    def _exact_compare(self, exact):
        _, op, lf, rf = exact
        return {"==": lf == rf, "!=": lf != rf, "<": lf < rf,
                "<=": lf <= rf, ">": lf > rf,
                ">=": lf >= rf}[op]

    def _int_code(self, v):
        if v == -9223372036854775808:
            return "(0 - 9223372036854775807 - 1)"
        return str(v)

    def _float_code(self, frac, neg_zero=False):
        got = self._round_float(frac, neg_zero)
        if got is None:
            return None
        if got[1]:
            return "(-1.0 * 0.0)"
        return repr(float(got[0]))

    def _materialize_exact(self, exact):
        """(code, type) for an exact constant at its default
        (or typed) type. Out-of-default-range untyped values
        get placeholder code; adapt_value and the default-type
        checks refuse them wherever Go would."""
        frac, kind, typed, neg_zero = exact
        ty = typed or kind
        if ty == "float":
            code = self._float_code(frac, neg_zero)
            return (code if code is not None else "0.0"), "float"
        v = int(frac)
        lo, hi = self._INT_RANGES["int"]
        if not lo <= v <= hi:
            return "0", ty
        return self._int_code(v), ty

    def _check_default_const(self, e, env, line):
        """Refuse an untyped constant that does not fit its
        default type (x := 1<<70, fmt.Println(1e999))."""
        exact = self.const_exact(e, env)
        if exact is None:
            return
        if not self._exact_ok(exact):
            if exact[0] == "invalid":
                self.diag(line, exact[1], exact[2])
            return
        frac, kind, typed, neg_zero = exact
        if typed is not None:
            return
        if kind == "float":
            if self._float_code(frac, neg_zero) is None:
                self.diag(line, "const-overflow",
                          "constant overflows float64")
        else:
            lo, hi = self._INT_RANGES[kind]
            if not lo <= frac <= hi:
                self.diag(line, "const-overflow",
                          "constant overflows %s" % kind)

    def _check_const_int(self, e, code, ty, env, line):
        """Code for an integer context (index, slice bound,
        make size): an untyped constant must be an integer
        that fits int64; a typed float constant is refused."""
        exact = self.const_exact(e, env)
        if exact is not None and not self._exact_ok(exact):
            if exact[0] == "invalid":
                self.diag(line, exact[1], exact[2])
            return code
        if self._exact_ok(exact):
            frac, kind, typed, neg_zero = exact
            if typed == "float":
                self.diag(line, "type-mismatch",
                          "float64 constant used as an integer")
            lo, hi = self._INT_RANGES["int"]
            if frac.denominator != 1 or not lo <= frac <= hi:
                self.diag(line, "const-overflow",
                          "constant overflows int")
            return self._int_code(int(frac))
        return code

    def const_int(self, e, env=None):
        """Integer value of an integer-kind constant, else
        None (a float constant is not an integer constant,
        even when its value is integral)."""
        exact = self.const_exact(e, env)
        if self._exact_ok(exact) and exact[1] != "float":
            return int(exact[0])
        return None

    def is_const_expr(self, e, env):
        k = e["kind"]
        if k in ("num", "str", "bool", "rune"):
            return True
        if k == "ident":
            return self._is_const_name(env, e["name"])
        if k == "unary":
            return self.is_const_expr(e["expr"], env)
        if k == "binary":
            return self.is_const_expr(e["left"], env) and \
                self.is_const_expr(e["right"], env)
        if k == "call":
            f = e["func"]
            return f["kind"] == "ident" and f["name"] in (
                "int", "int64", "byte", "rune", "float64",
                "string", "bool") and len(e["args"]) == 1 and \
                self.is_const_expr(e["args"][0], env)
        if k == "selector":
            return self.const_exact(e, env) is not None
        return False

    # ----- value adaptation / wrapping -----
    def wrap_code(self, code, ty):
        if ty == "byte":
            return "((%s) & 255)" % code
        if ty == "rune":
            return "(((%s) << 32) >> 32)" % code
        return code

    def adapt_or_none(self, e, code, ty, want, env=None):
        if want is None:
            return code, ty
        exact = self.const_exact(e, env) \
            if e is not None else None
        if exact is not None and not self._exact_ok(exact):
            if exact[0] == "compare" and want == "bool" \
                    and ty == "bool":
                return code, ty
            return None
        if self._exact_ok(exact):
            frac, kind, typed, neg_zero = exact
            if typed is not None:
                # A typed constant assigns only to its own
                # type; it does not adapt like an untyped one.
                if typed == want:
                    return self._materialize_exact(exact)
                return None
            if want in INTLIKE:
                lo, hi = self._INT_RANGES[want]
                if frac.denominator == 1 and lo <= frac <= hi:
                    return self._int_code(int(frac)), want
                return None
            if want == "float":
                fcode = self._float_code(frac, neg_zero)
                if fcode is not None:
                    return fcode, "float"
                return None
            return None
        if ty == want:
            return code, ty
        return None

    def adapt_value(self, e, code, ty, want, line, env=None):
        """(code, want) if a value of type ty may be assigned
        to want in Go, else refuse. Untyped constants adapt
        to byte/rune/float (with exact range checks); typed
        values never convert implicitly."""
        got = self.adapt_or_none(e, code, ty, want, env)
        if got is not None:
            return got
        exact = self.const_exact(e, env) \
            if e is not None else None
        if exact is not None and not self._exact_ok(exact) \
                and exact[0] == "invalid":
            self.diag(line, exact[1], exact[2])
        if self._exact_ok(exact) and exact[2] is None and \
                want in INTLIKE + ("float",):
            if exact[0].denominator != 1 and want in INTLIKE:
                self.diag(line, "type-mismatch",
                          "constant is truncated to integer")
            self.diag(line, "const-overflow",
                      "constant overflows %s" % want)
        self.diag(line, "type-mismatch",
                  "cannot use %s as %s (Go does not implicitly "
                  "convert)" % (ty, want))

    def bind_code(self, expr, code, ty):
        # Ache will not bind a mutable alias of an array/map
        # returned by a function (the strings helpers);
        # copy() gives the mutable value Go's slice header
        # assignment would. Identifiers keep aliasing.
        if expr is not None and expr["kind"] == "call" and \
                ty is not None and \
                (ty.startswith("[]") or ty.startswith("map[")):
            return "copy(%s)" % code
        return code

    def _multi_temps(self, codes, exprs, pad):
        """Capture simultaneous-assignment RHS values into
        temps. A container temp must be mutable or Ache
        rejects binding/assigning it to a mutable variable
        (let t = b; a = t). Making it mutable keeps Go's
        aliasing: a, b = b, a still shares backing arrays,
        so element writes stay visible through other
        aliases; copy() would silently break that. A call
        result stays immutable here because bind_code
        copy()s it at the binding, as for a single
        assignment."""
        lines = []
        temps = []
        for (code, ty), expr in zip(codes, exprs):
            tmp = self.fresh()
            temps.append(tmp)
            kw = "let"
            if ty is not None and (ty.startswith("[]")
                                   or ty.startswith("map[")) \
                    and expr["kind"] != "call":
                kw = "let mut"
            lines.append("%s%s %s = %s" % (pad, kw, tmp, code))
        return lines, [(t, ty) for t, (_, ty)
                       in zip(temps, codes)]

    def _may_call(self, e, env):
        """True if evaluating e may run user code (a declared
        function or method, which can mutate package-level
        variables). Package/builtin calls only count through
        their arguments."""
        if isinstance(e, list):
            return any(self._may_call(x, env) for x in e)
        if not isinstance(e, dict):
            return False
        if e.get("kind") == "call":
            f = e["func"]
            if f["kind"] == "ident":
                name = f["name"]
                if self.lookup(env, name) is None and \
                        name not in self.funcs and name in (
                        "int", "int64", "byte", "rune",
                        "float64", "string", "bool", "len",
                        "cap", "append", "delete", "copy",
                        "clear", "min", "max", "print",
                        "println", "panic", "recover", "new",
                        "complex", "real", "imag", "make"):
                    return self._may_call(e["args"], env)
                return True
            if f["kind"] == "selector":
                base = f["expr"]
                if base["kind"] == "ident" and \
                        base["name"] in SUPPORTED_IMPORTS and \
                        self.lookup(env, base["name"]) is None:
                    return self._may_call(e["args"], env)
                return True
            return True
        return any(self._may_call(v, env)
                   for v in e.values())

    def _is_global_name(self, env, name):
        return name in self.globals and not any(
            name in scope for scope in env[1:])

    def _may_alias_global(self, env, name):
        if self._is_global_name(env, name):
            return True
        var = self._var_id(env, name)
        if var is None:
            return False
        return any(other[0] == "global" for other in
                   self.slice_alias.get(var, {var}))

    def _refuse_reentrant(self, line, what):
        self.diag(line, "unsupported",
                  "%s is not converted: a call during "
                  "evaluation could mutate or rebind the "
                  "package-level container after Go captures "
                  "its header but before Ache uses it; split "
                  "the call into a separate statement first"
                  % what)

    def _check_multi_reentrant(self, exprs, env, line):
        """A slice captured into a simultaneous-assignment
        temp shares its Ache array object, so a later RHS
        call that appends/truncates through a package-level
        alias would change the temp's length where Go's
        captured header keeps the old length."""
        for i, expr in enumerate(exprs):
            if expr["kind"] != "ident":
                continue
            ty = self.lookup(env, expr["name"])
            if not ty or not ty.startswith("[]"):
                continue
            if not self._may_alias_global(env, expr["name"]):
                continue
            if any(self._may_call(e, env)
                   for e in exprs[i + 1:]):
                self._refuse_reentrant(
                    line, "simultaneous assignment capturing "
                    "%s before a call" % expr["name"])

    def _check_index_target_reentrant(self, target, rhs_exprs,
                                      env, line):
        if target["kind"] != "index":
            return
        base = target["expr"]
        if base["kind"] != "ident":
            return
        ty = self.lookup(env, base["name"])
        if not ty or not (ty.startswith("[]")
                          or ty.startswith("map[")):
            return
        if self._is_global_name(env, base["name"]) or \
                (ty.startswith("[]") and
                 self._may_alias_global(env, base["name"])):
            if self._may_call(target["index"], env) or \
                    any(self._may_call(e, env)
                        for e in rhs_exprs):
                self._refuse_reentrant(
                    line, "index assignment to %s with a call "
                    "in the index or right-hand side"
                    % base["name"])

    def contains_call(self, e):
        if isinstance(e, list):
            return any(self.contains_call(x) for x in e)
        if not isinstance(e, dict):
            return False
        if e.get("kind") in ("call", "make"):
            return True
        return any(self.contains_call(v) for v in e.values())

    def _decl_const_exact(self, expr, decl_ty, env):
        exact = self.const_exact(expr, env)
        if not self._exact_ok(exact):
            return None
        if decl_ty is not None:
            typed = self._typed_exact(exact, decl_ty)
            return typed if self._exact_ok(typed) else None
        return exact

    def decl_stmt(self, decl, const, env, indent):
        pad = "    " * indent
        names = decl["names"]
        exprs = decl["exprs"]
        if exprs and len(exprs) != len(names):
            self.diag(decl["line"], "syntax",
                      "assignment count mismatch")
        if decl["type"] == "builder":
            self.used_imports.add("strings")
        self._check_multi_reentrant(exprs, env, decl["line"])
        # Evaluate every initializer before declaring any name:
        # var a, b = b, a reads the outer a/b, and a blank
        # target still evaluates its initializer.
        self.hoist = []
        codes = [self.expr(e, env) for e in exprs]
        lines = [pad + h for h in self.hoist]
        self.hoist = None
        exacts = [self._decl_const_exact(e, decl["type"], env)
                  for e in exprs] if const else []
        if len(names) > 1:
            temp_lines, codes = self._multi_temps(
                codes, exprs, pad)
            lines += temp_lines
        alias_pairs = []
        if not const:
            for idx, name in enumerate(names):
                if name == "_":
                    continue
                ty = decl["type"] or (
                    codes[idx][1] if idx < len(codes) else None)
                if ty and ty.startswith("[]"):
                    expr = exprs[idx] if idx < len(exprs) \
                        else None
                    source = self._var_id(env, expr["name"]) \
                        if expr is not None and \
                        expr["kind"] == "ident" else None
                    alias_pairs.append(
                        (self._new_var_id(env, name), source))
        for idx, name in enumerate(names):
            ty = decl["type"]
            expr = exprs[idx] if idx < len(exprs) else None
            if const:
                if expr is None or not self.is_const_expr(
                        expr, env):
                    self.diag(decl["line"], "unsupported",
                              "const initializer must be a "
                              "constant expression")
            if expr is not None:
                code, ety = codes[idx]
                if ty is not None:
                    code, ety = self.adapt_value(
                        expr, code, ety, ty, decl["line"], env)
                ty = ty or ety
                if name == "_":
                    if len(names) == 1:
                        tmp = self.fresh()
                        lines.append("%slet %s = %s"
                                     % (pad, tmp, code))
                    continue
            else:
                if name == "_":
                    continue
                if ty and ty.startswith("[]") and \
                        ty[2:] == "string":
                    # Ache [] is an int array; seed a string
                    # array and truncate it to empty.
                    seed = self.fresh()
                    lines.append('%slet mut %s = [""]'
                                 % (pad, seed))
                    lines.append("%struncate(%s, 0)"
                                 % (pad, seed))
                    code = seed
                else:
                    if ty == "map[string]int":
                        # A zero-value map is nil in Go: reads
                        # and len work, but assignment panics.
                        # map_new() would silently accept the
                        # write, so refuse instead.
                        self.diag(decl["line"], "unsupported",
                                  "a nil map declaration is not "
                                  "converted (writing to it "
                                  "panics in Go); initialize "
                                  "with make(map[string]int) or "
                                  "a map literal")
                    code = self.zero_code(ty, decl["line"])
            if ty is None:
                self.diag(decl["line"], "ambiguous-type",
                          "cannot infer the type of %s" % name)
            if expr is not None and decl["type"] is None:
                self._check_default_const(
                    expr, env, decl["line"])
            if name in env[-1]:
                self.diag(decl["line"], "syntax",
                          "%s redeclared in this block" % name)
            env[-1][name] = ty
            if const:
                self._register_const(
                    env, name,
                    exacts[idx] if idx < len(exacts) else None,
                    global_=False)
            kw = "let" if const else "let mut"
            if not const:
                code = self.bind_code(expr, code, ty)
            lines.append("%s%s %s = %s"
                         % (pad, kw, self.ache_name(name), code))
        self._slice_rebind(alias_pairs)
        return lines

    def shortdecl(self, s, env, indent):
        pad = "    " * indent
        lhs, rhs = s["lhs"], s["rhs"]
        if len(lhs) == 2 and len(rhs) == 1 \
                and rhs[0]["kind"] == "index":
            return self.comma_ok(s, env, indent, declare=True)
        if len(lhs) == 2 and len(rhs) == 1 \
                and self._is_call_to(rhs[0], "strconv", "Atoi"):
            return self.atoi_stmt(s, env, indent, declare=True)
        if len(lhs) == 1 and len(rhs) == 1 \
                and rhs[0]["kind"] == "call" \
                and rhs[0]["func"]["kind"] == "ident" \
                and rhs[0]["func"]["name"] == "append" \
                and lhs[0]["kind"] == "ident" \
                and lhs[0]["name"] not in env[-1]:
            return self.append_lines(lhs[0], rhs[0], env,
                                     indent, declare=True)
        if len(rhs) == 1 and len(lhs) > 1:
            self.diag(s["line"], "multiple-returns",
                      "multiple assignment from one call is not "
                      "converted")
        if len(lhs) != len(rhs):
            self.diag(s["line"], "syntax",
                      "assignment count mismatch")
        for target in lhs:
            if target["kind"] != "ident":
                self.diag(s["line"], "unsupported",
                          ":= target must be a name")
        self._check_multi_reentrant(rhs, env, s["line"])
        # All RHS values first, into temps when there is more
        # than one: a, b := b, a in a nested block reads the
        # outer a/b, and _ := f() still calls f.
        self.hoist = []
        codes = [self.expr(e, env) for e in rhs]
        lines = [pad + h for h in self.hoist]
        self.hoist = None
        if len(lhs) > 1:
            temp_lines, codes = self._multi_temps(
                codes, rhs, pad)
            lines += temp_lines
        alias_pairs = []
        for target, expr, (code, ty) in zip(lhs, rhs, codes):
            name = target["name"]
            if name == "_":
                continue
            want = env[-1].get(name, ty)
            if want and want.startswith("[]"):
                tid = self._var_id(env, name) \
                    if name in env[-1] else \
                    self._new_var_id(env, name)
                source = self._var_id(env, expr["name"]) \
                    if expr["kind"] == "ident" else None
                alias_pairs.append((tid, source))
        for target, expr, (code, ty) in zip(lhs, rhs, codes):
            name = target["name"]
            if name == "_":
                if len(lhs) == 1:
                    tmp = self.fresh()
                    lines.append("%slet %s = %s"
                                 % (pad, tmp, code))
                continue
            if name not in env[-1]:
                self._check_default_const(expr, env, s["line"])
                env[-1][name] = ty
                lines.append("%slet mut %s = %s"
                             % (pad, self.ache_name(name),
                                self.bind_code(expr, code, ty)))
            else:
                if self._is_const_name(env, name):
                    self.diag(s["line"], "unsupported",
                              "assignment to const %s" % name)
                code, ty = self.adapt_value(
                    expr, code, ty, env[-1][name], s["line"],
                    env)
                lines.append("%s%s = %s"
                             % (pad, self.ache_name(name),
                                self.bind_code(expr, code, ty)))
        self._slice_rebind(alias_pairs)
        return lines

    def _is_call_to(self, e, pkg, name):
        return e["kind"] == "call" \
            and e["func"]["kind"] == "selector" \
            and e["func"]["expr"]["kind"] == "ident" \
            and e["func"]["expr"]["name"] == pkg \
            and e["func"]["name"] == name

    def comma_ok(self, s, env, indent, declare):
        pad = "    " * indent
        idx = s["rhs"][0]
        mty = self.type_of(idx["expr"], env)
        if mty != "map[string]int":
            self.diag(s["line"], "unsupported",
                      "comma-ok form is only converted for "
                      "map[string]int reads")
        if idx["expr"]["kind"] == "ident" and \
                self._is_global_name(env, idx["expr"]["name"]) \
                and self._may_call(idx["index"], env):
            self._refuse_reentrant(
                s["line"], "comma-ok read of %s with a call "
                "in the key" % idx["expr"]["name"])
        if not declare:
            for target in s["lhs"]:
                self._check_index_target_reentrant(
                    target, [idx["index"]], env, s["line"])
        lines = []
        plans = []
        if not declare:
            # LHS index expressions evaluate before the RHS.
            for target in s["lhs"]:
                pl, plan = self.prepare_target(
                    target, env, indent, s["line"])
                lines += pl
                plans.append(plan)
        self.hoist = []
        mcode, _ = self.expr(idx["expr"], env)
        kcode, kty = self.expr(idx["index"], env)
        lines += [pad + h for h in self.hoist]
        self.hoist = None
        if kty != "string":
            self.diag(s["line"], "type-mismatch",
                      "map key must be a string")
        # Capture map and key once: re-emitting the key
        # expression in map_has and map_get would call it
        # twice.
        mt = self.fresh()
        kt = self.fresh()
        lines.append("%slet %s = %s" % (pad, mt, mcode))
        lines.append("%slet %s = %s" % (pad, kt, kcode))
        vt = self.fresh()
        okt = self.fresh()
        lines.append("%slet %s = map_get_or(%s, %s, 0)"
                     % (pad, vt, mt, kt))
        lines.append("%slet %s = map_has(%s, %s)"
                     % (pad, okt, mt, kt))
        for target, code, ty, plan in zip(
                s["lhs"], (vt, okt), ("int", "bool"),
                plans or (None, None)):
            if declare and target["kind"] == "ident" \
                    and target["name"] != "_" \
                    and target["name"] not in env[-1]:
                env[-1][target["name"]] = ty
                lines.append("%slet mut %s = %s"
                             % (pad,
                                self.ache_name(target["name"]),
                                code))
            elif target["kind"] == "ident" \
                    and target["name"] == "_":
                continue
            else:
                lines += self.assign_target(
                    target, code, ty, env, indent, s["line"],
                    plan=plan)
        return lines

    def atoi_stmt(self, s, env, indent, declare):
        pad = "    " * indent
        call = s["rhs"][0]
        self.used_imports.add("strconv")
        if len(call["args"]) != 1:
            self.diag(s["line"], "syntax", "strconv.Atoi takes "
                      "one argument")
        # Only the blank-error form converts: n, _ := Atoi(s).
        # A checked error would need Go error semantics.
        err_target = s["lhs"][1]
        if not (err_target["kind"] == "ident"
                and err_target["name"] == "_"):
            self.diag(s["line"], "unsupported",
                      "strconv.Atoi with a checked error is not "
                      "converted; use n, _ := strconv.Atoi(s) "
                      "only where the input is known valid "
                      "(invalid input traps)")
        if not declare:
            self._check_index_target_reentrant(
                s["lhs"][0], [call["args"][0]], env, s["line"])
        lines = []
        plan = None
        if not declare:
            lines, plan = self.prepare_target(
                s["lhs"][0], env, indent, s["line"])
        self.hoist = []
        code, ty = self.expr(call["args"][0], env)
        lines += [pad + h for h in self.hoist]
        self.hoist = None
        if ty != "string":
            self.diag(s["line"], "type-mismatch",
                      "strconv.Atoi needs a string")
        target = s["lhs"][0]
        if declare and target["kind"] == "ident" \
                and target["name"] != "_" \
                and target["name"] not in env[-1]:
            env[-1][target["name"]] = "int"
            lines.append("%slet mut %s = parse_int(%s)"
                         % (pad, self.ache_name(target["name"]),
                            code))
        elif target["kind"] == "ident" \
                and target["name"] == "_":
            tmp = self.fresh()
            lines.append("%slet %s = parse_int(%s)"
                         % (pad, tmp, code))
        else:
            tmp = self.fresh()
            lines.append("%slet %s = parse_int(%s)"
                         % (pad, tmp, code))
            lines += self.assign_target(
                target, tmp, "int", env, indent, s["line"],
                plan=plan)
        return lines

    def assign(self, s, env, indent):
        pad = "    " * indent
        lhs, rhs = s["lhs"], s["rhs"]
        if len(lhs) == 2 and len(rhs) == 1 \
                and rhs[0]["kind"] == "index":
            return self.comma_ok(s, env, indent, declare=False)
        if len(lhs) == 2 and len(rhs) == 1 \
                and self._is_call_to(rhs[0], "strconv", "Atoi"):
            return self.atoi_stmt(s, env, indent, declare=False)
        if len(rhs) == 1 and len(lhs) > 1:
            self.diag(s["line"], "multiple-returns",
                      "multiple assignment from one call is not "
                      "converted")
        if len(lhs) != len(rhs):
            self.diag(s["line"], "syntax",
                      "assignment count mismatch")
        if len(lhs) == 1 and len(rhs) == 1 \
                and rhs[0]["kind"] == "call" \
                and rhs[0]["func"]["kind"] == "ident" \
                and rhs[0]["func"]["name"] == "append" \
                and self.lookup(env, "append") is None:
            return self.append_lines(lhs[0], rhs[0], env,
                                     indent, declare=False)
        # Slice truncation: xs = xs[:n]
        if len(lhs) == 1 and rhs[0]["kind"] == "sliceexpr" \
                and lhs[0]["kind"] == "ident" \
                and rhs[0]["expr"]["kind"] == "ident" \
                and rhs[0]["expr"]["name"] == lhs[0]["name"]:
            ty = self.lookup(env, lhs[0]["name"])
            if ty and ty.startswith("[]"):
                if rhs[0]["lo"] is not None:
                    self.diag(s["line"], "unsupported",
                              "reslicing with a low bound is not "
                              "converted (backing-array aliasing)")
                hi = rhs[0]["hi"]
                if hi is None:
                    return []
                if self._may_alias_global(
                        env, lhs[0]["name"]) and \
                        self._may_call(hi, env):
                    self._refuse_reentrant(
                        s["line"], "truncating %s with a call "
                        "in the bound" % lhs[0]["name"])
                self._check_slice_alias(
                    env, lhs[0]["name"], s["line"],
                    "truncating")
                self.hoist = []
                hcode, hty = self.expr(hi, env)
                lines = [pad + h for h in self.hoist]
                self.hoist = None
                if hty not in INTLIKE and not self._exact_ok(
                        self.const_exact(hi, env)):
                    self.diag(s["line"], "type-mismatch",
                              "slice bound must be an integer")
                hcode = self._check_const_int(
                    hi, hcode, hty, env, s["line"])
                lines.append("%struncate(%s, %s)"
                             % (pad,
                                self.ache_name(lhs[0]["name"]),
                                hcode))
                return lines
        for target in lhs:
            self._check_index_target_reentrant(
                target, rhs, env, s["line"])
        self._check_multi_reentrant(rhs, env, s["line"])
        # Go evaluation order: LHS index expressions first,
        # then every RHS, then the assignments left to right.
        lines = []
        plans = []
        for target in lhs:
            pl, plan = self.prepare_target(
                target, env, indent, s["line"])
            lines += pl
            plans.append(plan)
        self.hoist = []
        codes = [self.expr(e, env) for e in rhs]
        lines += [pad + h for h in self.hoist]
        self.hoist = None
        if len(lhs) > 1 or lhs[0]["kind"] != "ident":
            temp_lines, codes = self._multi_temps(
                codes, rhs, pad)
            lines += temp_lines
        for target, expr, (code, ty), plan in zip(
                lhs, rhs, codes, plans):
            if target["kind"] == "ident" \
                    and target["name"] == "_":
                if len(lhs) == 1:
                    tmp = self.fresh()
                    lines.append("%slet %s = %s"
                                 % (pad, tmp, code))
                continue
            lines += self.assign_target(
                target, code, ty, env, indent, s["line"],
                expr=expr, plan=plan)
        alias_pairs = []
        for target, expr in zip(lhs, rhs):
            if target["kind"] != "ident" or \
                    target["name"] == "_":
                continue
            ty = self.lookup(env, target["name"])
            if ty and ty.startswith("[]"):
                source = self._var_id(env, expr["name"]) \
                    if expr["kind"] == "ident" else None
                alias_pairs.append(
                    (self._var_id(env, target["name"]), source))
        self._slice_rebind(alias_pairs)
        return lines

    def prepare_target(self, target, env, indent, line):
        """Evaluate an assignment target's index/key (and a
        non-trivial container) into temps, in Go's order:
        before any RHS. Returns (lines, plan)."""
        pad = "    " * indent
        if target["kind"] != "index":
            if target["kind"] == "selector" and \
                    self.contains_call(target["expr"]):
                self.diag(line, "unsupported",
                          "field assignment through a call "
                          "result is not converted")
            return [], None
        cty = self.type_of(target["expr"], env)
        self.hoist = []
        ccode, _ = self.expr(target["expr"], env)
        icode, ity = self.expr(target["index"], env)
        lines = [pad + h for h in self.hoist]
        self.hoist = None
        if target["expr"]["kind"] != "ident":
            tmp = self.fresh()
            lines.append("%slet %s = %s" % (pad, tmp, ccode))
            ccode = tmp
        if cty and cty.startswith("[]"):
            icode = self._check_const_int(
                target["index"], icode, ity, env, line)
            ity = "int" if self._exact_ok(self.const_exact(
                target["index"], env)) else ity
        itmp = self.fresh()
        lines.append("%slet %s = %s" % (pad, itmp, icode))
        return lines, {"cty": cty, "ccode": ccode,
                       "icode": itmp, "ity": ity}

    def assign_target(self, target, code, ty, env, indent,
                      line, expr=None, plan=None):
        pad = "    " * indent
        k = target["kind"]
        if k == "ident":
            name = target["name"]
            if name == "_":
                return []
            known = self.lookup(env, name)
            if known is None:
                self.diag(line, "unknown-name",
                          "assignment to undeclared %s" % name)
            if self._is_const_name(env, name):
                self.diag(line, "unsupported",
                          "assignment to const %s" % name)
            code, ty = self.adapt_value(expr, code, ty, known,
                                        line, env)
            return ["%s%s = %s"
                    % (pad, self.ache_name(name),
                       self.bind_code(expr, code, ty))]
        if k == "index":
            if plan is None:
                _, plan = self.prepare_target(
                    target, env, indent, line)
                # prepare_target lines are dropped here only
                # when the caller already evaluated the target
                # through a plan; direct callers pass a plan.
            cty, ccode = plan["cty"], plan["ccode"]
            icode, ity = plan["icode"], plan["ity"]
            if cty == "map[string]int":
                if ity != "string":
                    self.diag(line, "type-mismatch",
                              "map key must be a string")
                code, ty = self.adapt_value(
                    expr, code, ty, "int", line, env)
                return ["%smap_set(%s, %s, %s)"
                        % (pad, ccode, icode, code)]
            if cty and cty.startswith("[]"):
                if ity not in INTLIKE:
                    self.diag(line, "type-mismatch",
                              "slice index must be an integer")
                code, ty = self.adapt_value(
                    expr, code, ty, cty[2:], line, env)
                return ["%s%s[%s] = %s" % (pad, ccode, icode,
                                           code)]
            if cty == "string":
                self.diag(line, "unsupported",
                          "strings are immutable in Go and Ache; "
                          "build a new string")
            self.diag(line, "unsupported",
                      "index assignment on %s is not converted"
                      % cty)
        if k == "selector":
            oty = self.type_of(target["expr"], env)
            ocode, _ = self.expr(target["expr"], env)
            if oty and oty.startswith("struct:"):
                fields = dict(self.structs[oty[7:]])
                if target["name"] not in fields:
                    self.diag(line, "unknown-field",
                              "%s has no field %s"
                              % (oty[7:], target["name"]))
                code, ty = self.adapt_value(
                    expr, code, ty, fields[target["name"]],
                    line, env)
                return ["%s%s.%s = %s" % (pad, ocode,
                                          target["name"], code)]
            self.diag(line, "unsupported",
                      "field assignment on %s is not converted"
                      % oty)
        self.diag(line, "unsupported",
                  "assignment target is not converted")

    def _binary_code(self, op, lcode, lty, rcode, rty, line,
                     rexpr=None, env=None):
        """Code+type for lcode op rcode with Go semantics,
        shared by binary expressions and compound assignment.
        Operands are already evaluated left to right."""
        if op == "+" and lty == "string" and rty == "string":
            return "(%s + %s)" % (lcode, rcode), "string"
        if op in ("<<", ">>"):
            if lty not in INTLIKE or rty not in INTLIKE:
                self.diag(line, "type-mismatch",
                          "shift needs integer operands")
            helper = "go_shl" if op == "<<" else "go_shr"
            self.helpers.add(helper)
            return self.wrap_code(
                "%s(%s, %s)" % (helper, lcode, rcode), lty), lty
        rexact = self.const_exact(rexpr, env) \
            if rexpr is not None else None
        if lty != rty or (self._exact_ok(rexact)
                          and rexact[2] is None):
            # Untyped constant on the right adapts to the left
            # type (compound assignment, byte + 200, ...),
            # with exact range checks even when the emitted
            # types already match (float += 1e999).
            rcode, rty = self.adapt_value(
                rexpr, rcode, rty, lty, line, env)
        if lty not in ("int", "byte", "rune", "float"):
            self.diag(line, "type-mismatch",
                      "operator %s on %s" % (op, lty))
        if op in ("%", "&", "|", "^", "&^") and lty == "float":
            self.diag(line, "type-mismatch",
                      "operator %s needs integer operands" % op)
        if op == "&^":
            return self.wrap_code(
                "(%s & (0 - 1 ^ %s))" % (lcode, rcode), lty), lty
        if op == "/" and lty in INTLIKE:
            self.helpers.add("go_div")
            return self.wrap_code(
                "go_div(%s, %s)" % (lcode, rcode), lty), lty
        if op == "%" and lty in INTLIKE:
            self.helpers.add("go_mod")
            return self.wrap_code(
                "go_mod(%s, %s)" % (lcode, rcode), lty), lty
        return self.wrap_code(
            "(%s %s %s)" % (lcode, op, rcode), lty), lty

    def compound(self, s, env, indent):
        pad = "    " * indent
        lhs = s["lhs"]
        self._check_index_target_reentrant(
            lhs, [s["rhs"]], env, s["line"])
        lines = []
        plan = None
        if lhs["kind"] == "index":
            lines, plan = self.prepare_target(
                lhs, env, indent, s["line"])
        elif lhs["kind"] == "selector" and \
                self.contains_call(lhs["expr"]):
            self.diag(s["line"], "unsupported",
                      "field assignment through a call result "
                      "is not converted")
        # Old value is read before the RHS runs (x += f()
        # where f mutates x reads the old x), and the target
        # index is evaluated exactly once.
        self.hoist = []
        lcode, lty = self.expr(lhs, env) \
            if lhs["kind"] != "index" else (None, None)
        lines += [pad + h for h in self.hoist]
        self.hoist = None
        if lhs["kind"] == "index":
            cty = plan["cty"]
            if cty == "map[string]int":
                lcode = "map_get_or(%s, %s, 0)" % (
                    plan["ccode"], plan["icode"])
                lty = "int"
            elif cty and cty.startswith("[]"):
                lcode = "%s[%s]" % (plan["ccode"],
                                    plan["icode"])
                lty = cty[2:]
            else:
                self.diag(s["line"], "unsupported",
                          "compound assignment on %s is not "
                          "converted" % cty)
        if lhs["kind"] == "ident" and \
                self.lookup(env, lhs["name"]) is None:
            self.diag(s["line"], "unknown-name",
                      "undeclared %s" % lhs["name"])
        old = self.fresh()
        lines.append("%slet %s = %s" % (pad, old, lcode))
        self.hoist = []
        rcode, rty = self.expr(s["rhs"], env)
        lines += [pad + h for h in self.hoist]
        self.hoist = None
        if s["op"] in ("<<", ">>") and self._exact_ok(
                self.const_exact(s["rhs"], env)):
            rcode = self._check_const_int(
                s["rhs"], rcode, rty, env, s["line"])
            rty = "int"
        combined, _ = self._binary_code(
            s["op"], old, lty, rcode, rty, s["line"],
            rexpr=s["rhs"], env=env)
        lines += self.assign_target(
            lhs, combined, lty, env, indent, s["line"],
            plan=plan)
        return lines

    def incdec(self, s, env, indent):
        pad = "    " * indent
        op = "+" if s["op"] == "++" else "-"
        lhs = s["lhs"]
        self._check_index_target_reentrant(
            lhs, [], env, s["line"])
        lines = []
        plan = None
        if lhs["kind"] == "index":
            lines, plan = self.prepare_target(
                lhs, env, indent, s["line"])
            cty = plan["cty"]
            if cty == "map[string]int":
                lcode = "map_get_or(%s, %s, 0)" % (
                    plan["ccode"], plan["icode"])
                lty = "int"
            elif cty and cty.startswith("[]"):
                lcode = "%s[%s]" % (plan["ccode"],
                                    plan["icode"])
                lty = cty[2:]
            else:
                self.diag(s["line"], "unsupported",
                          "increment on %s is not converted"
                          % cty)
        else:
            self.hoist = []
            lcode, lty = self.expr(lhs, env)
            lines += [pad + h for h in self.hoist]
            self.hoist = None
        if lty not in INTLIKE and lty != "float":
            self.diag(s["line"], "type-mismatch",
                      "increment needs a number, not %s" % lty)
        one = "1.0" if lty == "float" else "1"
        combined = self.wrap_code(
            "(%s %s %s)" % (lcode, op, one), lty)
        lines += self.assign_target(
            lhs, combined, lty, env, indent, s["line"],
            plan=plan)
        return lines

    def expr_stmt(self, s, env, indent):
        pad = "    " * indent
        e = s["expr"]
        # append as a statement must be assigned in Go; a bare
        # append call is legal Go but discards the result.
        self.hoist = []
        code, ty = self.expr(e, env, stmt=True)
        lines = [pad + h for h in self.hoist]
        self.hoist = None
        if code:
            lines.append(pad + code)
        return lines

    def return_stmt(self, s, env, indent):
        pad = "    " * indent
        if not s["exprs"]:
            if self.cur_ret is not None:
                self.diag(s["line"], "type-mismatch",
                          "missing return value")
            return [pad + "return"]
        if len(s["exprs"]) > 1:
            self.diag(s["line"], "multiple-returns",
                      "multiple return values are not converted")
        self.hoist = []
        code, ty = self.expr(s["exprs"][0], env)
        lines = [pad + h for h in self.hoist]
        self.hoist = None
        if self.cur_ret is None:
            self.diag(s["line"], "type-mismatch",
                      "returning a value from a void function")
        code, ty = self.adapt_value(
            s["exprs"][0], code, ty, self.cur_ret, s["line"],
            env)
        lines.append(pad + "return " + code)
        return lines

    def if_stmt(self, s, env, indent, _wrapped=False):
        pad = "    " * indent
        if s["init"] is not None and not _wrapped:
            # Init scope covers cond/body/else and ends after
            # the if; wrap so it cannot leak past it.
            return [pad + "if true {"] \
                + self.if_stmt(s, env, indent + 1, True) \
                + [pad + "}"]
        lines = []
        env.append({})
        if s["init"] is not None:
            lines += self.stmt(s["init"], env, indent)
        self.hoist = []
        ccode, cty = self.expr(s["cond"], env)
        lines += [pad + h for h in self.hoist]
        self.hoist = None
        if cty != "bool":
            self.diag(s["line"], "type-mismatch",
                      "if condition must be bool, not %s" % cty)
        lines.append("%sif %s {" % (pad, ccode))
        before = dict(self.slice_alias)
        lines += self.block(s["body"], env, indent + 1)
        then_state = dict(self.slice_alias)
        self.slice_alias = dict(before)
        if s["els"] is not None:
            lines.append(pad + "} else {")
            lines += self.block(s["els"], env, indent + 1)
        # Either branch may have run: keep every alias
        # either one leaves possible.
        self._merge_slice_alias(then_state, self.slice_alias)
        lines.append(pad + "}")
        env.pop()
        return lines

    def for_stmt(self, s, env, indent, _wrapped=False):
        pad = "    " * indent
        if s["init"] is not None and not _wrapped:
            return [pad + "if true {"] \
                + self.for_stmt(s, env, indent + 1, True) \
                + [pad + "}"]
        lines = []
        env.append({})
        if s["init"] is not None:
            lines += self.stmt(s["init"], env, indent)
        if s["cond"] is not None:
            self.hoist = None  # hoisted constructs cannot
            # re-run per iteration in a loop condition
            ccode, cty = self.expr(s["cond"], env)
            if cty != "bool":
                self.diag(s["line"], "type-mismatch",
                          "for condition must be bool")
            lines.append("%swhile %s {" % (pad, ccode))
        else:
            lines.append(pad + "while true {")
        post = s["post"]
        before = dict(self.slice_alias)
        self._loop_alias_preunion(env, s["body"], post)

        def emit_post(env2, ind2, post=post, env=env):
            if post is None:
                return []
            # Emitted at a continue: its alias effects must
            # not leak into the rest of the body emission.
            saved = dict(self.slice_alias)
            try:
                return self.stmt(post, env, ind2)
            finally:
                self.slice_alias = saved

        self.loop_post.append(emit_post if post else None)
        saved_switch = self.switch_depth
        self.switch_depth = 0
        lines += self.block(s["body"], env, indent + 1)
        self.switch_depth = saved_switch
        self.loop_post.pop()
        if post is not None:
            lines += self.stmt(post, env, indent + 1)
        # The loop may run zero times.
        self._merge_slice_alias(before, self.slice_alias)
        lines.append(pad + "}")
        env.pop()
        return lines

    def _range_var_lines(self, s, env, pad, pairs):
        """pairs: [(name, type, code)] for range variables.
        Declare form lets inside the loop body; assign form
        writes the existing variables (visible after the
        loop, as in Go)."""
        lines = []
        for name, ty, code in pairs:
            if name == "_":
                continue
            if s["declare"]:
                env[-1][name] = ty
                lines.append("%s    let mut %s = %s"
                             % (pad, self.ache_name(name), code))
            else:
                known = self.lookup(env, name)
                if known is None:
                    self.diag(s["line"], "unknown-name",
                              "range assignment to undeclared "
                              "%s" % name)
                if self._is_const_name(env, name):
                    self.diag(s["line"], "unsupported",
                              "assignment to const %s" % name)
                if known != ty:
                    self.diag(s["line"], "type-mismatch",
                              "range variable %s is %s, not %s"
                              % (name, known, ty))
                lines.append("%s    %s = %s"
                             % (pad, self.ache_name(name), code))
        return lines

    def _range_body(self, s, env, indent, post_tmp):
        self.loop_post.append(
            (lambda e2, i2, t=post_tmp:
             ["    " * i2 + "%s += 1" % t])
            if post_tmp else None)
        saved = self.switch_depth
        self.switch_depth = 0
        lines = self.block(s["body"], env, indent + 1)
        self.switch_depth = saved
        self.loop_post.pop()
        return lines

    def _check_range_source(self, s):
        # Appending to (or reassigning) the ranged slice in
        # the body: Go iterates the original length over the
        # original backing array; Ache arrays grow in place,
        # so element writes after a grow could be seen here
        # and not in Go. Refuse that shape.
        if s["expr"]["kind"] != "ident":
            return
        name = s["expr"]["name"]

        def walk(x):
            if isinstance(x, list):
                return any(walk(y) for y in x)
            if not isinstance(x, dict):
                return False
            if x.get("kind") in ("assign", "shortdecl"):
                for lhs in x.get("lhs", []):
                    if lhs.get("kind") == "ident" and \
                            lhs.get("name") == name and \
                            x["kind"] == "assign":
                        return True
            if x.get("kind") in ("compound", "incdec"):
                lhs = x.get("lhs") or {}
                if lhs.get("kind") == "ident" and \
                        lhs.get("name") == name:
                    return True
            return any(walk(v) for v in x.values())
        if walk(s["body"]):
            self.diag(s["line"], "unsupported",
                      "assigning to %s while ranging over it "
                      "is not converted (backing-array "
                      "aliasing); range over a copy or use an "
                      "index loop" % name)

    def range_stmt(self, s, env, indent):
        pad = "    " * indent
        vars_ = [v["name"] for v in s["vars"]]
        ety = self.type_of(s["expr"], env)
        lines = []
        env.append({})
        before = dict(self.slice_alias)
        self._loop_alias_preunion(env, s["body"])
        try:
            result = self._range_stmt(s, env, indent, vars_,
                                      ety, lines)
        finally:
            env.pop()
        # The loop may run zero times.
        self._merge_slice_alias(before, self.slice_alias)
        return result

    def _range_stmt(self, s, env, indent, vars_, ety, lines):
        pad = "    " * indent
        if ety and ety.startswith("[]"):
            elem = ety[2:]
            if len(vars_) > 2:
                self.diag(s["line"], "syntax", "bad range vars")
            self._check_range_source(s)
            self.hoist = []
            ecode, _ = self.expr(s["expr"], env)
            lines += [pad + h for h in self.hoist]
            self.hoist = None
            # Evaluate the range expression once and snapshot
            # the length: Go fixes both before the first
            # iteration, even if the body appends.
            src = self.fresh()
            lines.append("%slet %s = %s" % (pad, src, ecode))
            ntmp = self.fresh()
            lines.append("%slet %s = len(%s)"
                         % (pad, ntmp, src))
            tmp = self.fresh()
            lines.append("%slet mut %s = 0" % (pad, tmp))
            lines.append("%swhile %s < %s {"
                         % (pad, tmp, ntmp))
            pairs = []
            if len(vars_) >= 1:
                pairs.append((vars_[0], "int", tmp))
            if len(vars_) == 2:
                pairs.append((vars_[1], elem,
                              "%s[%s]" % (src, tmp)))
            lines += self._range_var_lines(s, env, pad, pairs)
            lines += self._range_body(s, env, indent, tmp)
            lines.append("%s    %s += 1" % (pad, tmp))
            lines.append(pad + "}")
            return lines
        if ety == "map[string]int":
            # Only the collect-keys idiom converts: Go map
            # order is randomized, Ache map_keys is sorted,
            # which is one of the orders Go may produce.
            if len(vars_) == 1 and self._is_collect_keys(s):
                self.hoist = []
                ecode, _ = self.expr(s["expr"], env)
                lines += [pad + h for h in self.hoist]
                self.hoist = None
                keys = self.fresh()
                lines.append("%slet %s = map_keys(%s)"
                             % (pad, keys, ecode))
                tmp = self.fresh()
                lines.append("%slet mut %s = 0" % (pad, tmp))
                lines.append("%swhile %s < len(%s) {"
                             % (pad, tmp, keys))
                lines += self._range_var_lines(
                    s, env, pad,
                    [(vars_[0], "string",
                      "%s[%s]" % (keys, tmp))])
                lines += self._range_body(s, env, indent, tmp)
                lines.append("%s    %s += 1" % (pad, tmp))
                lines.append(pad + "}")
                return lines
            if len(vars_) == 0:
                # No variables: only the iteration count is
                # observable, and that is len(m) in any order.
                self.hoist = []
                ecode, _ = self.expr(s["expr"], env)
                lines += [pad + h for h in self.hoist]
                self.hoist = None
                tmp = self.fresh()
                lines.append("%slet mut %s = 0" % (pad, tmp))
                lines.append("%swhile %s < map_len(%s) {"
                             % (pad, tmp, ecode))
                lines += self._range_body(s, env, indent, tmp)
                lines.append("%s    %s += 1" % (pad, tmp))
                lines.append(pad + "}")
                return lines
            self.diag(s["line"], "map-order",
                      "ranging over a map is not converted "
                      "(Go order is randomized); collect keys, "
                      "sort them, then range over the slice")
        if ety == "string":
            if len(vars_) > 2:
                self.diag(s["line"], "syntax", "bad range vars")
            self.helpers.add("go_decode_rune")
            self.helpers.add("go_rune_len")
            self.hoist = []
            ecode, _ = self.expr(s["expr"], env)
            lines += [pad + h for h in self.hoist]
            self.hoist = None
            src = self.fresh()
            lines.append("%slet %s = %s" % (pad, src, ecode))
            tmp = self.fresh()
            lines.append("%slet mut %s = 0" % (pad, tmp))
            lines.append("%swhile %s < len(%s) {"
                         % (pad, tmp, src))
            pairs = []
            if len(vars_) >= 1:
                pairs.append((vars_[0], "int", tmp))
            if len(vars_) == 2:
                pairs.append((vars_[1], "rune",
                              "go_decode_rune(%s, %s)"
                              % (src, tmp)))
            lines += self._range_var_lines(s, env, pad, pairs)
            # Continue must advance by the rune width, which
            # depends on the current position.
            self.loop_post.append(
                lambda e2, i2, t=tmp, src=src:
                ["    " * i2 + "%s += go_rune_len(%s, %s)"
                 % (t, src, t)])
            saved = self.switch_depth
            self.switch_depth = 0
            lines += self.block(s["body"], env, indent + 1)
            self.switch_depth = saved
            self.loop_post.pop()
            lines.append("%s    %s += go_rune_len(%s, %s)"
                         % (pad, tmp, src, tmp))
            lines.append(pad + "}")
            return lines
        if ety in INTLIKE:
            if len(vars_) > 1:
                self.diag(s["line"], "syntax", "bad range vars")
            self._check_default_const(s["expr"], env, s["line"])
            self.hoist = []
            ecode, _ = self.expr(s["expr"], env)
            lines += [pad + h for h in self.hoist]
            self.hoist = None
            ntmp = self.fresh()
            lines.append("%slet %s = %s" % (pad, ntmp, ecode))
            tmp = self.fresh()
            lines.append("%slet mut %s = 0" % (pad, tmp))
            lines.append("%swhile %s < %s {"
                         % (pad, tmp, ntmp))
            if vars_:
                lines += self._range_var_lines(
                    s, env, pad, [(vars_[0], ety, tmp)])
            lines += self._range_body(s, env, indent, tmp)
            lines.append("%s    %s += 1" % (pad, tmp))
            lines.append(pad + "}")
            return lines
        self.diag(s["line"], "unsupported",
                  "range over %s is not converted" % ety)

    def _is_collect_keys(self, s):
        body = s["body"]
        if len(body) != 1:
            return False
        st = body[0]
        if st["kind"] != "assign" or len(st["lhs"]) != 1 \
                or len(st["rhs"]) != 1:
            return False
        rhs = st["rhs"][0]
        return rhs["kind"] == "call" \
            and rhs["func"]["kind"] == "ident" \
            and rhs["func"]["name"] == "append" \
            and len(rhs["args"]) == 2 \
            and rhs["args"][1]["kind"] == "ident" \
            and rhs["args"][1]["name"] == s["vars"][0]["name"]

    def switch_stmt(self, s, env, indent, _wrapped=False):
        pad = "    " * indent
        if s["init"] is not None and not _wrapped:
            return [pad + "if true {"] \
                + self.switch_stmt(s, env, indent + 1, True) \
                + [pad + "}"]
        lines = []
        env.append({})
        if s["init"] is not None:
            lines += self.stmt(s["init"], env, indent)
        tag_code = None
        tag_ty = None
        if s["tag"] is not None:
            self.hoist = []
            tag_code, tag_ty = self.expr(s["tag"], env)
            lines += [pad + h for h in self.hoist]
            self.hoist = None
            if tag_ty not in INTLIKE + ("string", "bool",
                                        "float"):
                self.diag(s["line"], "unsupported",
                          "switch on %s is not converted" % tag_ty)
            self._check_default_const(s["tag"], env, s["line"])
            if tag_ty == "string":
                self.helpers.add("go_strcmp")
            tmp = self.fresh()
            lines.append("%slet %s = %s" % (pad, tmp, tag_code))
            tag_code = tmp
        cases = []
        default = None
        # One hoist session across all case values: a hoisted
        # construct in a case would run before the switch,
        # even when an earlier case matches, so refuse it.
        self.hoist = []
        for vals, body, cline in s["cases"]:
            if vals is None:
                if default is not None:
                    self.diag(cline, "syntax",
                              "duplicate default in switch")
                default = body
                continue
            conds = []
            for v in vals:
                vcode, vty = self.expr(v, env)
                if tag_code is not None:
                    vcode, vty = self.adapt_value(
                        v, vcode, vty, tag_ty, cline, env)
                    if tag_ty == "string":
                        conds.append("go_strcmp(%s, %s) == 0"
                                     % (tag_code, vcode))
                    else:
                        conds.append("%s == %s"
                                     % (tag_code, vcode))
                else:
                    if vty != "bool":
                        self.diag(cline, "type-mismatch",
                                  "tagless switch cases must "
                                  "be bool")
                    conds.append(vcode)
            cases.append((" || ".join(conds), body))
        if self.hoist:
            self.diag(s["line"], "unsupported",
                      "a switch case needing a hoisted "
                      "statement is not converted; compute it "
                      "before the switch")
        self.hoist = None

        def emit_cases(idx, ind):
            p = "    " * ind
            before = dict(self.slice_alias)
            if idx >= len(cases):
                if default is not None:
                    self.switch_depth += 1
                    out = self.block(default, env, ind)
                    self.switch_depth -= 1
                    self._merge_slice_alias(
                        before, self.slice_alias)
                    return out
                return []
            cond, body = cases[idx]
            out = ["%sif %s {" % (p, cond)]
            self.switch_depth += 1
            out += self.block(body, env, ind + 1)
            self.switch_depth -= 1
            case_state = dict(self.slice_alias)
            self.slice_alias = dict(before)
            rest = emit_cases(idx + 1, ind + 1)
            self._merge_slice_alias(case_state,
                                    self.slice_alias)
            if rest:
                out.append(p + "} else {")
                out += rest
            out.append(p + "}")
            return out

        lines += emit_cases(0, indent)
        env.pop()
        return lines

    # ---------- emission: expressions ----------
    def type_of(self, e, env):
        """Best-effort type without emitting (for dispatch)."""
        k = e["kind"]
        if k == "ident":
            return self.lookup(env, e["name"])
        if k == "index":
            ct = self.type_of(e["expr"], env)
            if ct == "map[string]int":
                return "int"
            if ct and ct.startswith("[]"):
                return ct[2:]
            if ct == "string":
                return "byte"
            return None
        if k == "selector":
            if e["expr"]["kind"] == "ident" and \
                    e["expr"]["name"] == "math" and \
                    self.lookup(env, "math") is None:
                return "float"
            ot = self.type_of(e["expr"], env)
            if ot and ot.startswith("struct:"):
                return dict(self.structs.get(ot[7:], [])) \
                    .get(e["name"])
            return None
        if k == "composite":
            return e["type"]
        if k == "make":
            return e["type"]
        if k == "str":
            return "string"
        if k == "rune":
            return "rune"
        if k == "num":
            if e["text"].lower().startswith(("0x", "0b", "0o")):
                return "int"
            return "float" if any(c in e["text"]
                                  for c in ".eE") else "int"
        if k == "bool":
            return "bool"
        if k == "unary":
            return "bool" if e["op"] == "!" else \
                self.type_of(e["expr"], env)
        if k == "binary":
            if e["op"] in ("&&", "||", "==", "!=", "<",
                           "<=", ">", ">="):
                return "bool"
            lt = self.type_of(e["left"], env)
            if lt == "string" and e["op"] == "+":
                return "string"
            return lt
        if k == "sliceexpr":
            return "string" if self.type_of(
                e["expr"], env) == "string" else None
        if k == "call":
            f = e["func"]
            if f["kind"] == "ident":
                name = f["name"]
                if self.lookup(env, name) is not None:
                    return None
                sig = self.funcs.get(name)
                if sig:
                    return sig[1]
                if name in ("int", "int64"):
                    return "int"
                if name in ("byte", "rune", "float64",
                            "string", "bool"):
                    return {"float64": "float"}.get(name, name)
                if name == "len":
                    return "int"
                if name in ("min", "max") and e["args"]:
                    return self.type_of(e["args"][0], env)
                if name == "append" and e["args"]:
                    return self.type_of(e["args"][0], env)
                return None
            if f["kind"] == "selector":
                base = f["expr"]
                if base["kind"] == "ident" and \
                        base["name"] in SUPPORTED_IMPORTS and \
                        self.lookup(env, base["name"]) is None:
                    pkg, m = base["name"], f["name"]
                    table = {
                        ("fmt", "Sprint"): "string",
                        ("fmt", "Sprintln"): "string",
                        ("fmt", "Sprintf"): "string",
                        ("strings", "ToUpper"): "string",
                        ("strings", "ToLower"): "string",
                        ("strings", "TrimSpace"): "string",
                        ("strings", "Fields"): "[]string",
                        ("strings", "Split"): "[]string",
                        ("strings", "Join"): "string",
                        ("strings", "Replace"): "string",
                        ("strings", "ReplaceAll"): "string",
                        ("strings", "Repeat"): "string",
                        ("strings", "Contains"): "bool",
                        ("strings", "HasPrefix"): "bool",
                        ("strings", "HasSuffix"): "bool",
                        ("strings", "Index"): "int",
                        ("strings", "LastIndex"): "int",
                        ("strings", "Count"): "int",
                        ("strconv", "Itoa"): "string",
                    }
                    if (pkg, m) in table:
                        return table[(pkg, m)]
                    if pkg == "math":
                        return "float"
                    return None
                ot = self.type_of(base, env)
                if ot == "builder":
                    return {"String": "string",
                            "Len": "int"}.get(f["name"])
                if ot and ot.startswith("struct:"):
                    sig = self.methods.get((ot[7:], f["name"]))
                    return sig[1] if sig else None
        return None

    def expr(self, e, env, stmt=False):
        k = e["kind"]
        handler = getattr(self, "e_" + k, None)
        if handler is None:
            self.diag(e["line"], "unsupported",
                      "expression %s is not converted" % k)
        return handler(e, env, stmt)

    def e_num(self, e, env, stmt=False):
        exact = self.const_exact(e, env)
        if not self._exact_ok(exact):
            self.diag(e["line"], exact[1], exact[2])
        # A literal outside its default type gets placeholder
        # code from _materialize_exact; adapt_value and the
        # default-type checks refuse it where Go would, and
        # exact contexts (comparison, larger constant
        # arithmetic) never emit it.
        return self._materialize_exact(exact)

    def e_str(self, e, env, stmt=False):
        if "\x00" in e["text"]:
            self.diag(e["line"], "string-nul",
                      "string literal contains a NUL byte, "
                      "which Ache strings cannot represent")
        return ache_str(e["text"]), "string"

    def e_rune(self, e, env, stmt=False):
        return str(e["code"]), "rune"

    def e_bool(self, e, env, stmt=False):
        return ("true" if e["val"] else "false"), "bool"

    def e_nil(self, e, env, stmt=False):
        self.diag(e["line"], "unsupported",
                  "nil is not converted; Ache has no null")

    def e_ident(self, e, env, stmt=False):
        name = e["name"]
        ty = self.lookup(env, name)
        if ty is not None:
            return self.ache_name(name), ty
        if name == "init":
            self.diag(e["line"], "unsupported",
                      "init cannot be called or used as a "
                      "value")
        if name in self.funcs:
            self.diag(e["line"], "unsupported",
                      "function %s used as a value is not "
                      "converted" % name)
        self.diag(e["line"], "unknown-name",
                  "undeclared name %s" % name)

    def e_unary(self, e, env, stmt=False):
        op = e["op"]
        exact = self.const_exact(e, env)
        if exact is not None and not self._exact_ok(exact) \
                and exact[0] == "invalid":
            self.diag(e["line"], exact[1], exact[2])
        if self._exact_ok(exact):
            return self._materialize_exact(exact)
        code, ty = self.expr(e["expr"], env)
        if op == "!":
            if ty != "bool":
                self.diag(e["line"], "type-mismatch",
                          "! needs bool")
            return "(!%s)" % code, "bool"
        if op == "-":
            if ty not in INTLIKE and ty != "float":
                self.diag(e["line"], "type-mismatch",
                          "unary - needs a number")
            if ty == "float":
                # 0 - x turns +0.0 into +0.0; Go negation
                # gives -0.0. Multiplication by -1.0 is
                # exact and flips the sign of zero, finite
                # values, infinities and NaNs alike.
                return "(-1.0 * (%s))" % code, ty
            return self.wrap_code("(0 - %s)" % code, ty), ty
        if op == "+":
            if ty not in INTLIKE and ty != "float":
                self.diag(e["line"], "type-mismatch",
                          "unary + needs a number")
            return code, ty
        if op == "^":
            if ty not in INTLIKE:
                self.diag(e["line"], "type-mismatch",
                          "^ complement needs an integer")
            return self.wrap_code("(0 - 1 ^ %s)" % code, ty), ty
        self.diag(e["line"], "unsupported", "unary %s" % op)

    def e_binary(self, e, env, stmt=False):
        op = e["op"]
        exact = self.const_exact(e, env)
        if exact is not None and not self._exact_ok(exact):
            if exact[0] == "invalid":
                self.diag(e["line"], exact[1], exact[2])
            if exact[0] == "compare":
                return ("true" if self._exact_compare(exact)
                        else "false"), "bool"
        if self._exact_ok(exact):
            # Fold constant arithmetic exactly; emitting it as
            # int64/float64 operations would wrap or round
            # where Go keeps arbitrary precision until the
            # value is typed.
            return self._materialize_exact(exact)
        if op in ("/", "%"):
            rexact = self.const_exact(e["right"], env)
            if self._exact_ok(rexact) and rexact[0] == 0 and \
                    self.type_of(e["left"], env) in INTLIKE:
                self.diag(e["line"], "syntax",
                          "division by constant zero")
        if op in ("<<", ">>"):
            rexact = self.const_exact(e["right"], env)
            if self._exact_ok(rexact):
                if rexact[0].denominator != 1 or rexact[0] < 0:
                    self.diag(e["line"], "syntax",
                              "shift count must be a "
                              "non-negative integer constant")
                if rexact[0] > 9223372036854775807:
                    self.diag(e["line"], "const-overflow",
                              "shift count overflows int")
            lexact = self.const_exact(e["left"], env)
            if self._exact_ok(lexact) and lexact[2] is None:
                if lexact[1] == "float":
                    self.diag(e["line"], "type-mismatch",
                              "shift of a floating-point "
                              "constant")
                self._check_default_const(
                    e["left"], env, e["line"])
        lcode, lty = self.expr(e["left"], env)
        if op in ("&&", "||"):
            # The right operand runs only when the left one
            # does not decide the result. Hoisted lines run
            # before the whole statement, so a hoisted
            # construct on the right (make, a map literal,
            # ...) would evaluate unconditionally; refuse it
            # instead of dropping the short circuit. Inline
            # code stays in place and Ache && / || also
            # short-circuit, so plain calls still convert.
            saved_hoist = self._hoist
            saved_reason = self._no_hoist_reason
            self._hoist = None
            self._no_hoist_reason = (
                "the right operand of %s is evaluated "
                "conditionally" % op)
            try:
                rcode, rty = self.expr(e["right"], env)
            finally:
                self._hoist = saved_hoist
                self._no_hoist_reason = saved_reason
            if saved_hoist is not None and \
                    self._may_call(e["right"], env):
                # An inline call on the right runs in place;
                # a hoisted construct later in the statement
                # would jump ahead of it and reverse order.
                self._inline_call = True
        else:
            rcode, rty = self.expr(e["right"], env)
        if op in ("&&", "||"):
            if lty != "bool" or rty != "bool":
                self.diag(e["line"], "type-mismatch",
                          "%s needs bool operands" % op)
            return "(%s %s %s)" % (lcode, op, rcode), "bool"
        if op in ("<<", ">>"):
            rexact = self.const_exact(e["right"], env)
            if self._exact_ok(rexact):
                rcode = self._check_const_int(
                    e["right"], rcode, rty, env, e["line"])
                rty = "int"
            return self._binary_code(
                op, lcode, lty, rcode, rty, e["line"],
                rexpr=e["right"], env=env)
        # An untyped constant operand adapts to the other
        # operand's type, even when the emitted types already
        # match: a float variable plus 1e999 and an int
        # variable plus 1<<70 overflow in Go, and placeholder
        # code must not slip through as 0.
        if lty != rty:
            got = self.adapt_or_none(
                e["left"], lcode, lty, rty, env)
            if got is not None:
                lcode, lty = got
            else:
                got = self.adapt_or_none(
                    e["right"], rcode, rty, lty, env)
                if got is not None:
                    rcode, rty = got
        if lty == rty and lty in INTLIKE + ("float",):
            for side, code, ty in (
                    (e["left"], lcode, lty),
                    (e["right"], rcode, rty)):
                sexact = self.const_exact(side, env)
                if self._exact_ok(sexact) and \
                        sexact[2] is None:
                    code, ty = self.adapt_value(
                        side, code, ty, lty, e["line"], env)
                    if side is e["left"]:
                        lcode = code
                    else:
                        rcode = code
        if op in ("==", "!=", "<", "<=", ">", ">="):
            if lty != rty:
                self.diag(e["line"], "type-mismatch",
                          "comparing %s with %s" % (lty, rty))
            if lty == "string":
                self.helpers.add("go_strcmp")
                return "(go_strcmp(%s, %s) %s 0)" \
                    % (lcode, rcode, op), "bool"
            if op in ("==", "!="):
                if lty not in INTLIKE + ("float", "bool"):
                    self.diag(e["line"], "unsupported",
                              "equality on %s is not converted"
                              % lty)
            elif lty not in INTLIKE + ("float",):
                self.diag(e["line"], "type-mismatch",
                          "ordering needs numbers or strings")
            return "(%s %s %s)" % (lcode, op, rcode), "bool"
        if op == "+" and lty == "string" and rty == "string":
            return "(%s + %s)" % (lcode, rcode), "string"
        if lty != rty:
            self.diag(e["line"], "type-mismatch",
                      "operator %s on %s and %s (Go does not "
                      "implicitly convert)" % (op, lty, rty))
        return self._binary_code(
            op, lcode, lty, rcode, rty, e["line"],
            rexpr=e["right"], env=env)

    def e_index(self, e, env, stmt=False):
        cty = self.type_of(e["expr"], env)
        if e["expr"]["kind"] == "ident" and cty and \
                (cty.startswith("[]")
                 or cty.startswith("map[")) and \
                self._may_call(e["index"], env) and \
                (self._is_global_name(env, e["expr"]["name"])
                 or (cty.startswith("[]") and
                     self._may_alias_global(
                         env, e["expr"]["name"]))):
            self._refuse_reentrant(
                e["line"], "indexing %s with a call in the "
                "index" % e["expr"]["name"])
        ccode, _ = self.expr(e["expr"], env)
        icode, ity = self.expr(e["index"], env)
        if cty == "map[string]int":
            if ity != "string":
                self.diag(e["line"], "type-mismatch",
                          "map key must be a string")
            # Inline zero-value read: no hoisting, so the read
            # happens exactly where Go evaluates it, including
            # in loop conditions.
            return "map_get_or(%s, %s, 0)" % (ccode, icode), \
                "int"
        if cty and cty.startswith("[]"):
            if ity not in INTLIKE and not self._exact_ok(
                    self.const_exact(e["index"], env)):
                self.diag(e["line"], "type-mismatch",
                          "slice index must be an integer")
            icode = self._check_const_int(
                e["index"], icode, ity, env, e["line"])
            return "%s[%s]" % (ccode, icode), cty[2:]
        if cty == "string":
            if ity not in INTLIKE and not self._exact_ok(
                    self.const_exact(e["index"], env)):
                self.diag(e["line"], "type-mismatch",
                          "string index must be an integer")
            icode = self._check_const_int(
                e["index"], icode, ity, env, e["line"])
            return "byte_at(%s, %s)" % (ccode, icode), "byte"
        self.diag(e["line"], "unsupported",
                  "indexing %s is not converted" % cty)

    def e_sliceexpr(self, e, env, stmt=False):
        cty = self.type_of(e["expr"], env)
        if cty == "string":
            ccode, _ = self.expr(e["expr"], env)
            if e["hi"] is None and \
                    e["expr"]["kind"] not in ("ident", "str"):
                # len(ccode) would evaluate the container a
                # second time.
                if self.hoist is None:
                    self.diag(e["line"], "unsupported",
                              "string slice of a computed "
                              "value here is not converted "
                              "(%s)" % (self._no_hoist_reason or
                                        "loop condition"))
                tmp = self.fresh()
                self.add_hoist("let %s = %s" % (tmp, ccode),
                               e["line"])
                ccode = tmp
            lo = "0"
            if e["lo"] is not None:
                lo, lty = self.expr(e["lo"], env)
                if lty not in INTLIKE and not self._exact_ok(
                        self.const_exact(e["lo"], env)):
                    self.diag(e["line"], "type-mismatch",
                              "slice bound must be an integer")
                lo = self._check_const_int(
                    e["lo"], lo, lty, env, e["line"])
            hi = "len(%s)" % ccode
            if e["hi"] is not None:
                hi, hty = self.expr(e["hi"], env)
                if hty not in INTLIKE and not self._exact_ok(
                        self.const_exact(e["hi"], env)):
                    self.diag(e["line"], "type-mismatch",
                              "slice bound must be an integer")
                hi = self._check_const_int(
                    e["hi"], hi, hty, env, e["line"])
            return "slice(%s, %s, %s)" % (ccode, lo, hi), "string"
        self.diag(e["line"], "unsupported",
                  "slice expressions are not converted "
                  "(backing-array aliasing); only xs = xs[:n] "
                  "truncation and string slicing convert")

    def e_selector(self, e, env, stmt=False):
        # Package selector used as value (math.Pi).
        if e["expr"]["kind"] == "ident" \
                and e["expr"]["name"] in SUPPORTED_IMPORTS \
                and self.lookup(env, e["expr"]["name"]) is None:
            pkg = e["expr"]["name"]
            self.used_imports.add(pkg)
            if pkg not in self.imports:
                self.diag(e["line"], "unsupported-import",
                          "%s is used but not imported" % pkg)
            if pkg == "math" and e["name"] == "Pi":
                return repr(3.141592653589793), "float"
            if pkg == "math" and e["name"] == "E":
                return repr(2.718281828459045), "float"
            self.diag(e["line"], "unsupported",
                      "%s.%s is not converted" % (pkg, e["name"]))
        oty = self.type_of(e["expr"], env)
        ocode, _ = self.expr(e["expr"], env)
        if oty and oty.startswith("struct:"):
            fields = dict(self.structs.get(oty[7:], []))
            if e["name"] not in fields:
                self.diag(e["line"], "unknown-field",
                          "%s has no field %s (methods must be "
                          "called)" % (oty[7:], e["name"]))
            return "%s.%s" % (ocode, e["name"]), fields[e["name"]]
        self.diag(e["line"], "unsupported",
                  "selector on %s is not converted" % oty)

    def e_composite(self, e, env, stmt=False):
        ty = e["type"]
        if ty.startswith("[]"):
            elem = ty[2:]
            if elem not in ("int", "string", "byte", "rune"):
                self.diag(e["line"], "unsupported-type",
                          "only []int, []string, []byte and "
                          "[]rune slices are converted, not %s"
                          % ty)
            if not e["elems"]:
                # Ache infers an empty array's element type from
                # later pushes only for int; seed it explicitly.
                if self.hoist is None:
                    self.diag(e["line"], "unsupported",
                              "empty slice literal here is "
                              "not converted (%s)"
                              % (self._no_hoist_reason or
                                 "loop condition"))
                tmp = self.fresh()
                seed = '""' if elem == "string" else "0"
                self.add_hoist("let mut %s = [%s]"
                               % (tmp, seed), e["line"])
                self.add_hoist("truncate(%s, 0)" % tmp,
                               e["line"])
                return tmp, ty
            codes = []
            for key, val in e["elems"]:
                if key is not None:
                    self.diag(e["line"], "unsupported",
                              "indexed slice literals are not "
                              "converted")
                code, vty = self.expr(val, env)
                code, vty = self.adapt_value(
                    val, code, vty, elem, e["line"], env)
                codes.append(code)
            return "[%s]" % ", ".join(codes), ty
        if ty.startswith("map["):
            if ty != "map[string]int":
                self.diag(e["line"], "unsupported-type",
                          "only map[string]int is converted, "
                          "not %s" % ty)
            tmp = self.fresh()
            self.add_hoist("let mut %s = map_new()" % tmp,
                           e["line"])
            seen_keys = set()
            for key, val in e["elems"]:
                if key is None:
                    self.diag(e["line"], "syntax",
                              "map literal needs key: value")
                if key["kind"] == "str":
                    if key["text"] in seen_keys:
                        self.diag(e["line"], "syntax",
                                  "duplicate map key %r"
                                  % key["text"])
                    seen_keys.add(key["text"])
                self._in_hoist += 1
                kcode, kty = self.expr(key, env)
                vcode, vty = self.expr(val, env)
                self._in_hoist -= 1
                if kty != "string":
                    self.diag(e["line"], "type-mismatch",
                              "map key must be a string")
                vcode, vty = self.adapt_value(
                    val, vcode, vty, "int", e["line"], env)
                self.add_hoist("map_set(%s, %s, %s)"
                               % (tmp, kcode, vcode),
                               e["line"])
            return tmp, ty
        if ty.startswith("struct:"):
            name = ty[7:]
            if name not in self.structs:
                self.diag(e["line"], "unknown-type",
                          "unknown struct %s" % name)
            fields = self.structs[name]
            values = {}
            positional = []
            for key, val in e["elems"]:
                if key is None:
                    positional.append(val)
                else:
                    if key["kind"] != "ident":
                        self.diag(e["line"], "syntax",
                                  "bad struct literal key")
                    if key["name"] in values:
                        self.diag(e["line"], "syntax",
                                  "duplicate field %s in "
                                  "struct literal"
                                  % key["name"])
                    values[key["name"]] = val
            if positional and values:
                self.diag(e["line"], "syntax",
                          "mixed positional and keyed struct "
                          "literal")
            field_types = dict(fields)
            for fname in values:
                if fname not in field_types:
                    self.diag(e["line"], "unknown-field",
                              "%s has no field %s"
                              % (name, fname))
            if positional:
                if len(positional) != len(fields):
                    self.diag(e["line"], "syntax",
                              "struct literal needs %d values"
                              % len(fields))
                codes = []
                for (fname, fty), val in zip(fields,
                                             positional):
                    code, vty = self.expr(val, env)
                    code, vty = self.adapt_value(
                        val, code, vty, fty, e["line"], env)
                    codes.append(code)
                return "%s(%s)" % (name, ", ".join(codes)), ty
            # Keyed literal: Go evaluates values in source
            # order, not field order. Capture each into a
            # temp in source order when the orders differ.
            by_field = {}
            source_order = [k["name"] for k, _ in e["elems"]]
            field_order = [f for f, _ in fields
                           if f in values]
            reorder = source_order != field_order
            for key, val in e["elems"]:
                fname = key["name"]
                if reorder:
                    self._in_hoist += 1
                code, vty = self.expr(val, env)
                if reorder:
                    self._in_hoist -= 1
                code, vty = self.adapt_value(
                    val, code, vty, field_types[fname],
                    e["line"], env)
                if reorder and self.contains_call(val):
                    tmp = self.fresh()
                    self.add_hoist("let %s = %s" % (tmp, code),
                                   e["line"])
                    code = tmp
                by_field[fname] = code
            codes = []
            for fname, fty in fields:
                if fname in by_field:
                    codes.append(by_field[fname])
                else:
                    codes.append(self.zero_code(fty,
                                                e["line"]))
            return "%s(%s)" % (name, ", ".join(codes)), ty
        self.diag(e["line"], "unsupported-type",
                  "composite literal %s is not converted" % ty)

    # ---------- calls ----------
    def e_convslice(self, e, env, stmt=False):
        code, ty = self.expr(e["arg"], env)
        if ty != "string":
            self.diag(e["line"], "unsupported",
                      "%s conversion needs a string, not %s"
                      % (e["type"], ty))
        if self.hoist is None:
            self.diag(e["line"], "unsupported",
                      "%s conversion here is not "
                      "converted (%s)"
                      % (e["type"],
                         self._no_hoist_reason or
                         "loop condition"))
        tmp = self.fresh()
        seed = "0"
        self.add_hoist("let mut %s = [%s]" % (tmp, seed),
                       e["line"])
        self.add_hoist("truncate(%s, 0)" % tmp, e["line"])
        src = self.fresh()
        self._in_hoist += 1
        self.add_hoist("let %s = %s" % (src, code), e["line"])
        self._in_hoist -= 1
        idx = self.fresh()
        if e["type"] == "[]byte":
            self.add_hoist("let mut %s = 0" % idx, e["line"])
            self.add_hoist(
                "while %s < len(%s) { push(%s, byte_at(%s, %s)); %s += 1 }"
                % (idx, src, tmp, src, idx, idx), e["line"])
        else:
            self.helpers.add("go_rune_len")
            self.helpers.add("go_decode_rune")
            self.add_hoist("let mut %s = 0" % idx, e["line"])
            self.add_hoist(
                "while %s < len(%s) { push(%s, go_decode_rune(%s, %s)); %s += go_rune_len(%s, %s) }"
                % (idx, src, tmp, src, idx, idx, src, idx),
                e["line"])
        return tmp, e["type"]

    def e_call(self, e, env, stmt=False):
        f = e["func"]
        if e["spread"]:
            self.diag(e["line"], "unsupported",
                      "spread calls f(xs...) are not converted")
        result = None
        if f["kind"] == "selector" \
                and f["expr"]["kind"] == "ident" \
                and f["expr"]["name"] in SUPPORTED_IMPORTS \
                and self.lookup(env, f["expr"]["name"]) is None:
            result = self.pkg_call(f["expr"]["name"],
                                   f["name"], e, env, stmt)
            if f["expr"]["name"] == "fmt":
                self._mark_inline()
            return result
        if f["kind"] == "selector":
            result = self.method_call(f, e, env)
            self._mark_inline()
            return result
        if f["kind"] != "ident":
            self.diag(e["line"], "unsupported",
                      "calling a computed value is not converted")
        name = f["name"]
        if name == "init":
            self.diag(e["line"], "unsupported",
                      "init cannot be called explicitly")
        if self.lookup(env, name) is not None:
            self.diag(e["line"], "unsupported",
                      "calling %s, which is a variable here "
                      "(function values are not converted)"
                      % name)
        if name in self.funcs:
            params, ret = self.funcs[name]
            codes = self.checked_args(e, params, env)
            if ret is None and not stmt:
                self.diag(e["line"], "type-mismatch",
                          "%s returns nothing" % name)
            self._mark_inline()
            return "%s(%s)" % (name, ", ".join(codes)), ret
        if name in ("int", "int64", "float64", "string",
                    "byte", "rune", "bool"):
            return self.conversion(name, e, env)
        if name in NARROW_INTS:
            self.diag(e["line"], "unsupported-type",
                      "conversion to %s is not converted" % name)
        if name in self.structs:
            self.diag(e["line"], "unsupported",
                      "struct conversion %s(x) is not converted; "
                      "use a composite literal" % name)
        return self.builtin_call(name, e, env, stmt)

    def _mark_inline(self):
        if self.hoist is not None and self._in_hoist == 0:
            self._inline_call = True

    def checked_args(self, e, params, env):
        if len(e["args"]) != len(params):
            self.diag(e["line"], "syntax",
                      "expected %d arguments, got %d"
                      % (len(params), len(e["args"])))
        codes = []
        for arg, (pname, pty) in zip(e["args"], params):
            code, aty = self.expr(arg, env)
            code, aty = self.adapt_value(
                arg, code, aty, pty, e["line"], env)
            codes.append(code)
        return codes

    def conversion(self, name, e, env):
        if len(e["args"]) != 1:
            self.diag(e["line"], "syntax",
                      "conversion takes one argument")
        arg = e["args"][0]
        code, ty = self.expr(arg, env)
        exact = self.const_exact(arg, env)
        if exact is not None and not self._exact_ok(exact) \
                and exact[0] == "invalid":
            self.diag(e["line"], exact[1], exact[2])
        if name in ("int", "int64", "byte", "rune",
                    "float64") and self._exact_ok(exact):
            # Constant conversion must fit after truncation,
            # as in Go: byte(300) is a compile error,
            # int(-0.5) truncates to 0, and float64(1<<70)
            # rounds the exact value.
            want = {"int64": "int",
                    "float64": "float"}.get(name, name)
            typed = self._typed_exact(exact, want,
                                      truncate=True)
            if not self._exact_ok(typed):
                self.diag(e["line"], typed[1], typed[2])
            return self._materialize_exact(typed)
        if name in ("int", "int64", "byte", "rune"):
            want = "int" if name in ("int", "int64") else name
            if ty in INTLIKE:
                return self.wrap_code(code, want), want
            if ty == "float":
                # to_int truncates toward zero exactly, at
                # any magnitude that fits int64. Out-of-range
                # and NaN trap; Go leaves those
                # implementation-defined.
                return self.wrap_code(
                    "to_int(%s)" % code, want), want
            self.diag(e["line"], "unsupported",
                      "converting %s to %s is not converted"
                      % (ty, name))
        if name == "float64":
            if ty == "float":
                return code, "float"
            if ty in INTLIKE:
                return "to_float(%s)" % code, "float"
            self.diag(e["line"], "unsupported",
                      "converting %s to float64 is not converted"
                      % ty)
        if name == "string":
            if self._exact_ok(exact):
                if exact[2] == "float":
                    self.diag(e["line"], "type-mismatch",
                              "cannot convert float64 constant "
                              "to string")
                if -9223372036854775808 <= exact[0] \
                        <= 9223372036854775807:
                    code = self._int_code(int(exact[0]))
                else:
                    code = self._check_const_int(
                        arg, code, ty, env, e["line"])
                self.helpers.add("go_rune_str")
                return "go_rune_str(%s)" % code, "string"
            if ty in INTLIKE:
                # string(rune) UTF-8-encodes the code point;
                # chr() is a single raw byte.
                self.helpers.add("go_rune_str")
                return "go_rune_str(%s)" % code, "string"
            if ty == "string":
                return code, "string"
            if ty == "[]byte":
                self.helpers.add("go_bytes_str")
                return "go_bytes_str(%s)" % code, "string"
            if ty == "[]rune":
                self.helpers.add("go_runes_str")
                return "go_runes_str(%s)" % code, "string"
            self.diag(e["line"], "unsupported",
                      "converting %s to string is not converted"
                      % ty)
        if name == "bool" and ty == "bool":
            return code, "bool"
        self.diag(e["line"], "unsupported",
                  "conversion to %s is not converted" % name)

    def builtin_call(self, name, e, env, stmt):
        args = e["args"]
        if name == "len":
            if len(args) != 1:
                self.diag(e["line"], "syntax", "len takes one "
                          "argument")
            ty = self.type_of(args[0], env)
            code, _ = self.expr(args[0], env)
            if ty == "map[string]int":
                return "map_len(%s)" % code, "int"
            if ty == "string" or (ty and ty.startswith("[]")):
                return "len(%s)" % code, "int"
            self.diag(e["line"], "unsupported",
                      "len of %s is not converted" % ty)
        if name == "cap":
            self.diag(e["line"], "unsupported",
                      "cap is not converted (Ache arrays have "
                      "no visible capacity)")
        if name == "append":
            self.diag(e["line"], "unsupported",
                      "append must be assigned: xs = append(xs, "
                      "v) converts, a bare append value does not")
        if name == "make":
            return self.make_call(e, env)
        if name == "delete":
            if len(args) != 2:
                self.diag(e["line"], "syntax",
                          "delete takes two arguments")
            if not stmt:
                self.diag(e["line"], "unsupported",
                          "delete returns nothing")
            if args[0]["kind"] == "ident" and \
                    self._is_global_name(env, args[0]["name"]) \
                    and self._may_call(args[1], env):
                self._refuse_reentrant(
                    e["line"], "delete from %s with a call in "
                    "the key" % args[0]["name"])
            mty = self.type_of(args[0], env)
            mcode, _ = self.expr(args[0], env)
            kcode, kty = self.expr(args[1], env)
            if mty != "map[string]int" or kty != "string":
                self.diag(e["line"], "unsupported",
                          "delete is only converted for "
                          "map[string]int")
            return "map_remove(%s, %s)" % (mcode, kcode), None
        if name == "copy":
            self.diag(e["line"], "unsupported",
                      "copy is not converted")
        if name == "clear":
            self.diag(e["line"], "unsupported",
                      "clear is not converted")
        if name in ("min", "max"):
            if len(args) < 2:
                self.diag(e["line"], "syntax",
                          "%s needs at least two arguments" % name)
            codes = []
            tys = []
            for a in args:
                c, t = self.expr(a, env)
                codes.append(c)
                tys.append(t)
            want = None
            for a, t in zip(args, tys):
                exact = self.const_exact(a, env)
                if t in INTLIKE + ("float",) and not (
                        self._exact_ok(exact)
                        and exact[2] is None):
                    want = t
                    break
            if want is None:
                kinds = [self.const_exact(a, env)[1]
                         for a in args]
                want = "float" if "float" in kinds else \
                    "rune" if "rune" in kinds else "int"
            if want not in INTLIKE + ("float",):
                self.diag(e["line"], "unsupported",
                          "%s on %s is not converted"
                          % (name, want))
            codes = [self.adapt_value(a, c, t, want,
                                      e["line"], env)[0]
                     for a, c, t in zip(args, codes, tys)]
            code = codes[0]
            for c in codes[1:]:
                code = "%s(%s, %s)" % (name, code, c)
            return code, want
        if name == "print" or name == "println":
            self.diag(e["line"], "unsupported",
                      "builtin %s writes to stderr in Go; use "
                      "fmt.Println" % name)
        if name == "panic":
            self.diag(e["line"], "unsupported",
                      "panic is not converted")
        if name == "recover":
            self.diag(e["line"], "unsupported",
                      "recover is not converted")
        if name == "new":
            self.diag(e["line"], "unsupported",
                      "new (pointers) is not converted")
        if name == "complex" or name in ("real", "imag"):
            self.diag(e["line"], "unsupported",
                      "complex numbers are not converted")
        self.diag(e["line"], "unknown-call",
                  "call to unknown function %s; convert or "
                  "inline it first" % name)

    def make_call(self, e, env):
        # make(map[string]int) / make([]int, n) / make([]int, 0, c)
        # The type argument arrives as an expression node shape:
        # our parser cannot parse a bare type as an argument, so
        # make is intercepted earlier -- see expr_stmt/decl paths.
        self.diag(e["line"], "unsupported",
                  "make is only converted in a declaration: "
                  "xs := make([]int, n)")

    def method_call(self, f, e, env):
        oty = self.type_of(f["expr"], env)
        if oty == "builder":
            return self.builder_call(f, e, env)
        if oty and oty.startswith("struct:"):
            sname = oty[7:]
            sig = self.methods.get((sname, f["name"]))
            if sig is None:
                self.diag(e["line"], "unknown-call",
                          "%s has no method %s"
                          % (sname, f["name"]))
            params, ret = sig
            ocode, _ = self.expr(f["expr"], env)
            codes = self.checked_args(e, params, env)
            return "%s(%s)" % (
                self._method_name(sname, f["name"]),
                ", ".join([ocode] + codes)), ret
        self.diag(e["line"], "unsupported",
                  "method call on %s is not converted" % oty)

    def builder_call(self, f, e, env):
        # var b strings.Builder; b.WriteString(s); b.String()
        # The builder is an Ache string variable.
        if f["expr"]["kind"] != "ident":
            self.diag(e["line"], "unsupported",
                      "strings.Builder must be a plain variable")
        self.used_imports.add("strings")
        if f["name"] in ("WriteString", "WriteByte",
                         "WriteRune") and e["args"] and \
                self._is_global_name(env, f["expr"]["name"]) \
                and self._may_call(e["args"][0], env):
            self._refuse_reentrant(
                e["line"], "writing to package-level builder "
                "%s with a call in the argument"
                % f["expr"]["name"])
        name = self.ache_name(f["expr"]["name"])
        if f["name"] in ("WriteString", "WriteByte",
                         "WriteRune"):
            if len(e["args"]) != 1:
                self.diag(e["line"], "syntax",
                          "%s takes one argument" % f["name"])
            self._in_hoist += 1
            code, ty = self.expr(e["args"][0], env)
            self._in_hoist -= 1
            if f["name"] == "WriteString":
                if ty != "string":
                    self.diag(e["line"], "type-mismatch",
                              "WriteString needs a string")
                piece = code
            elif f["name"] == "WriteByte":
                code, ty = self.adapt_value(
                    e["args"][0], code, ty, "byte",
                    e["line"], env)
                piece = "chr(%s)" % code
            else:
                code, ty = self.adapt_value(
                    e["args"][0], code, ty, "rune",
                    e["line"], env)
                self.helpers.add("go_rune_str")
                piece = "go_rune_str(%s)" % code
            self.add_hoist("%s = %s + %s" % (name, name, piece),
                           e["line"])
            # Go returns (int, error) / error; statement only.
            return "", None
        if f["name"] == "String":
            if e["args"]:
                self.diag(e["line"], "syntax",
                          "String takes no arguments")
            return name, "string"
        if f["name"] == "Len":
            return "len(%s)" % name, "int"
        if f["name"] == "Reset":
            self.add_hoist('%s = ""' % name, e["line"])
            return "", None
        self.diag(e["line"], "unsupported",
                  "strings.Builder.%s is not converted"
                  % f["name"])

    def e_make(self, e, env, stmt=False):
        ty = e["type"]
        if ty == "map[string]int":
            if len(e["args"]) > 1:
                self.diag(e["line"], "syntax",
                          "make(map[string]int) takes at most "
                          "one size argument")
            if e["args"]:
                # The size hint is evaluated and must not be
                # negative, even though Ache maps ignore it.
                self._in_hoist += 1
                code, nty = self.expr(e["args"][0], env)
                self._in_hoist -= 1
                if nty not in INTLIKE and not self._exact_ok(
                        self.const_exact(e["args"][0], env)):
                    self.diag(e["line"], "type-mismatch",
                              "make size must be an integer")
                code = self._check_const_int(
                    e["args"][0], code, nty, env, e["line"])
                tmp = self.fresh()
                self.add_hoist("let %s = %s" % (tmp, code),
                               e["line"])
                self.add_hoist(
                    "if %s < 0 { exit(2) }" % tmp, e["line"])
            return "map_new()", ty
        if ty in ("[]int", "[]string", "[]byte", "[]rune"):
            if len(e["args"]) > 2:
                self.diag(e["line"], "syntax",
                          "make takes length and optional "
                          "capacity")
            tmp = self.fresh()
            seed = '""' if ty == "[]string" else "0"
            self.add_hoist("let mut %s = [%s]" % (tmp, seed),
                           e["line"])
            self.add_hoist("truncate(%s, 0)" % tmp, e["line"])
            if e["args"]:
                # Length (and capacity) are evaluated once,
                # in order, and checked: Go panics on a
                # negative length or capacity below length.
                # Capacity itself is otherwise unobservable
                # in the converted subset (cap is refused).
                self._in_hoist += 1
                ncode, nty = self.expr(e["args"][0], env)
                ccode = None
                if len(e["args"]) == 2:
                    ccode, cty = self.expr(e["args"][1], env)
                    if cty not in INTLIKE and \
                            not self._exact_ok(
                                self.const_exact(
                                    e["args"][1], env)):
                        self.diag(e["line"], "type-mismatch",
                                  "make capacity must be an "
                                  "integer")
                    ccode = self._check_const_int(
                        e["args"][1], ccode, cty, env,
                        e["line"])
                self._in_hoist -= 1
                if nty not in INTLIKE and not self._exact_ok(
                        self.const_exact(e["args"][0], env)):
                    self.diag(e["line"], "type-mismatch",
                              "make length must be an integer")
                ncode = self._check_const_int(
                    e["args"][0], ncode, nty, env, e["line"])
                nt = self.fresh()
                self.add_hoist("let %s = %s" % (nt, ncode),
                               e["line"])
                self.add_hoist(
                    "if %s < 0 { exit(2) }" % nt, e["line"])
                if ccode is not None:
                    ct = self.fresh()
                    self.add_hoist("let %s = %s" % (ct, ccode),
                                   e["line"])
                    self.add_hoist(
                        "if %s < %s { exit(2) }" % (ct, nt),
                        e["line"])
                zero = '""' if ty == "[]string" else "0"
                cnt = self.fresh()
                self.add_hoist("let mut %s = 0" % cnt,
                               e["line"])
                self.add_hoist(
                    "while %s < %s { push(%s, %s); %s += 1 }"
                    % (cnt, nt, tmp, zero, cnt), e["line"])
            return tmp, ty
        self.diag(e["line"], "unsupported-type",
                  "make(%s) is not converted" % ty)

    def append_lines(self, target, call, env, indent, declare):
        """xs = append(xs, v...) / xs := append(ys, v)."""
        pad = "    " * indent
        if target["kind"] != "ident":
            self.diag(call["line"], "unsupported",
                      "append target must be a plain variable")
        if len(call["args"]) < 1:
            self.diag(call["line"], "syntax",
                      "append needs a slice")
        src_ty = self.type_of(call["args"][0], env)
        if not src_ty or not src_ty.startswith("[]"):
            self.diag(call["line"], "type-mismatch",
                      "append needs a slice")
        elem = src_ty[2:]
        if elem not in ("int", "string", "byte", "rune"):
            self.diag(call["line"], "unsupported-type",
                      "append on %s is not converted" % src_ty)
        blank = target["name"] == "_"
        name = self.fresh() if blank else \
            self.ache_name(target["name"])
        same = call["args"][0]["kind"] == "ident" and \
            call["args"][0]["name"] == target["name"] and \
            not blank
        if not same and not blank and \
                call["args"][0]["kind"] not in ("composite",
                                                "make"):
            # append may write into spare capacity shared with
            # the source slice; a copy would silently diverge
            # (ys := append(xs, 3) then append(xs, 9) overwrites
            # ys[2] in Go when cap(xs) > len(xs)).
            if declare and target["name"] not in env[-1]:
                env[-1][target["name"]] = src_ty
            self.diag(call["line"], "unsupported",
                      "append into a different variable is not "
                      "converted (backing-array aliasing); use "
                      "xs = append(xs, v)")
        if declare and not blank:
            if target["name"] in env[-1]:
                self.diag(call["line"], "unsupported",
                          ":= with append to an existing "
                          "variable; use =")
            if same:
                self.diag(call["line"], "unknown-name",
                          "append source %s is not declared"
                          % target["name"])
        if not declare and not blank:
            known = self.lookup(env, target["name"])
            if known is None:
                self.diag(call["line"], "unknown-name",
                          "assignment to undeclared %s"
                          % target["name"])
            if known != src_ty:
                self.diag(call["line"], "type-mismatch",
                          "cannot assign %s to %s (%s)"
                          % (src_ty, target["name"], known))
            # push grows the shared Ache array; an alias
            # would grow too, where Go keeps its length.
            self._check_slice_alias(
                env, target["name"], call["line"],
                "appending to")
        if call["args"][0]["kind"] == "ident" and \
                self._may_alias_global(
                    env, call["args"][0]["name"]) and \
                any(self._may_call(a, env)
                    for a in call["args"][1:]):
            self._refuse_reentrant(
                call["line"], "append to %s with a call in "
                "the appended values"
                % call["args"][0]["name"])
        lines = []
        # Source first, then every value into a temp, then the
        # copy/push: append(ys, f()) where f mutates ys copies
        # the mutated elements, as Go does.
        self.hoist = []
        scode, _ = self.expr(call["args"][0], env)
        lines += [pad + h for h in self.hoist]
        self.hoist = None
        if not same and call["args"][0]["kind"] != "ident":
            stmp = self.fresh()
            lines.append("%slet %s = %s" % (pad, stmp, scode))
            scode = stmp
        temps = []
        for arg in call["args"][1:]:
            self.hoist = []
            code, ty = self.expr(arg, env)
            lines += [pad + h for h in self.hoist]
            self.hoist = None
            code, ty = self.adapt_value(
                arg, code, ty, elem, call["line"], env)
            tmp = self.fresh()
            temps.append(tmp)
            lines.append("%slet %s = %s" % (pad, tmp, code))
        seed = '""' if elem == "string" else "0"
        if declare or blank:
            if not blank:
                env[-1][target["name"]] = src_ty
            lines.append("%slet mut %s = [%s]"
                         % (pad, name, seed))
            lines.append("%struncate(%s, 0)" % (pad, name))
            tmp = self.fresh()
            lines.append("%sfor %s in %s { push(%s, %s) }"
                         % (pad, tmp, scode, name, tmp))
        elif not same:
            lines.append("%struncate(%s, 0)" % (pad, name))
            tmp = self.fresh()
            lines.append("%sfor %s in %s { push(%s, %s) }"
                         % (pad, tmp, scode, name, tmp))
        for tmp in temps:
            lines.append("%spush(%s, %s)" % (pad, name, tmp))
        if declare and not blank:
            self._slice_rebind(
                [(self._new_var_id(env, target["name"]), None)])
        elif not blank and not same:
            self._slice_rebind(
                [(self._var_id(env, target["name"]), None)])
        return lines

    # ---------- package calls ----------
    def pkg_call(self, pkg, name, e, env, stmt):
        self.used_imports.add(pkg)
        if pkg not in self.imports:
            self.diag(e["line"], "unsupported-import",
                      "%s is used but not imported" % pkg)
        handler = getattr(self, "pkg_%s" % pkg, None)
        return handler(name, e, env, stmt)

    def arg_codes(self, e, env):
        return [self.expr(a, env) for a in e["args"]]

    def pkg_fmt(self, name, e, env, stmt):
        if name in ("Println", "Print", "Sprint", "Sprintln"):
            codes = self.arg_codes(e, env)
            for a in e["args"]:
                self._check_default_const(a, env, e["line"])
            parts = []
            for i, (code, ty) in enumerate(codes):
                if i > 0:
                    # Go Println always spaces; Print spaces
                    # only between non-string operands.
                    if name in ("Println", "Sprintln") \
                            or (codes[i - 1][1] != "string"
                                and ty != "string"):
                        parts.append('" "')
                parts.append(self.format_value(code, ty, e))
            joined = " + ".join(parts) if parts else '""'
            if name == "Println":
                return "print(%s)" % joined, None
            if name == "Sprintln":
                return "(%s + \"\\n\")" % joined, "string"
            if name == "Sprint":
                return "(%s)" % joined, "string"
            # fmt.Print: no newline. Ache print adds one, so use
            # the byte-writing path only if available; refuse.
            self.diag(e["line"], "unsupported",
                      "fmt.Print (no newline) is not converted; "
                      "use fmt.Println")
        if name in ("Printf", "Sprintf"):
            return self.printf(name, e, env)
        if name in ("Errorf",):
            self.diag(e["line"], "unsupported",
                      "fmt.Errorf (errors) is not converted")
        if name.startswith("Scan"):
            self.diag(e["line"], "unsupported",
                      "fmt.%s (stdin scanning) is not converted"
                      % name)
        self.diag(e["line"], "unknown-call",
                  "fmt.%s is not converted" % name)

    def format_value(self, code, ty, e):
        if ty == "string":
            return code
        if ty in INTLIKE:
            return "str(%s)" % code
        if ty == "float":
            self.helpers.add("go_ftoa")
            return "go_ftoa(%s)" % code
        if ty == "bool":
            self.helpers.add("go_bool_str")
            return "go_bool_str(%s)" % code
        if ty in ("[]int", "[]string", "[]byte", "[]rune"):
            self.diag(e["line"], "unsupported",
                      "printing a slice with fmt is not "
                      "converted; loop and print elements")
        if ty and ty.startswith("struct:"):
            self.diag(e["line"], "unsupported",
                      "printing a struct with fmt is not "
                      "converted; print its fields")
        if ty == "map[string]int":
            self.diag(e["line"], "unsupported",
                      "printing a map with fmt is not converted; "
                      "loop over sorted keys")
        self.diag(e["line"], "unsupported",
                  "formatting %s is not converted" % ty)

    def printf(self, name, e, env):
        if not e["args"] or e["args"][0]["kind"] != "str":
            self.diag(e["line"], "unsupported",
                      "fmt.%s needs a literal format string"
                      % name)
        fmt = e["args"][0]["text"]
        args = self.arg_codes(
            {"args": e["args"][1:], "line": e["line"]}, env)
        for a in e["args"][1:]:
            self._check_default_const(a, env, e["line"])
        parts = []
        buf = ""
        ai = 0
        i = 0
        while i < len(fmt):
            c = fmt[i]
            if c != "%":
                buf += c
                i += 1
                continue
            if i + 1 < len(fmt) and fmt[i + 1] == "%":
                buf += "%"
                i += 2
                continue
            m = re.match(r"%([-+ #0]*)(\d+)?(\.(\d*))?([a-zA-Z])",
                         fmt[i:])
            if not m:
                self.diag(e["line"], "unsupported",
                          "bad format verb at %r" % fmt[i:i + 8])
            flags, width, _, prec, verb = m.groups()
            if flags or width:
                self.diag(e["line"], "unsupported",
                          "format flags/width %%%s%s are not "
                          "converted" % (flags or "", width or ""))
            if ai >= len(args):
                self.diag(e["line"], "syntax",
                          "not enough arguments for format")
            code, ty = args[ai]
            ai += 1
            if buf:
                parts.append(ache_str(buf))
                buf = ""
            if prec is not None and verb != "f":
                # Precision means something different for
                # every verb (%.3g significant digits, %.3s
                # truncation, %.5d zero padding); ignoring it
                # would silently print the wrong thing.
                self.diag(e["line"], "unsupported",
                          "format precision %%.%s%s is not "
                          "converted; only %%.Nf converts"
                          % (prec, verb))
            if verb == "d":
                if ty not in INTLIKE:
                    self.diag(e["line"], "type-mismatch",
                              "%%d needs int, got %s" % ty)
                parts.append("str(%s)" % code)
            elif verb == "s":
                if ty != "string":
                    self.diag(e["line"], "type-mismatch",
                              "%%s needs string, got %s" % ty)
                parts.append(code)
            elif verb == "v":
                parts.append(self.format_value(code, ty, e))
            elif verb == "t":
                if ty != "bool":
                    self.diag(e["line"], "type-mismatch",
                              "%%t needs bool")
                self.helpers.add("go_bool_str")
                parts.append("go_bool_str(%s)" % code)
            elif verb == "q":
                if ty != "string":
                    self.diag(e["line"], "type-mismatch",
                              "%%q needs string")
                self.helpers.add("go_quote")
                parts.append("go_quote(%s)" % code)
            elif verb == "c":
                if ty not in INTLIKE:
                    self.diag(e["line"], "type-mismatch",
                              "%%c needs an integer")
                self.helpers.add("go_rune_str")
                parts.append("go_rune_str(%s)" % code)
            elif verb == "f":
                if ty != "float":
                    self.diag(e["line"], "type-mismatch",
                              "%%f needs float64")
                places = int(prec) if prec else 6
                if prec == "":
                    places = 0
                if places > 1000:
                    self.diag(e["line"], "unsupported",
                              "%%f precision above 1000 is "
                              "not converted")
                self.helpers.add("go_fixed")
                parts.append("go_fixed(%s, %d)" % (code, places))
            elif verb == "g":
                if ty != "float":
                    self.diag(e["line"], "type-mismatch",
                              "%%g needs float64")
                self.helpers.add("go_ftoa")
                parts.append("go_ftoa(%s)" % code)
            else:
                self.diag(e["line"], "unsupported",
                          "format verb %%%s is not converted"
                          % verb)
            i += m.end()
        if buf:
            parts.append(ache_str(buf))
        if ai != len(args):
            self.diag(e["line"], "syntax",
                      "too many arguments for format")
        joined = " + ".join(parts) if parts else '""'
        if name == "Sprintf":
            return "(%s)" % joined, "string"
        # Printf: print adds a newline; only convert when the
        # format itself ends with \n, and strip it.
        if fmt.endswith("\n"):
            if parts and parts[-1].startswith('"') \
                    and parts[-1].endswith('\\n"'):
                parts[-1] = parts[-1][:-3] + '"'
                if parts[-1] == '""':
                    parts.pop()
                joined = " + ".join(parts) if parts else '""'
                return "print(%s)" % joined, None
        self.diag(e["line"], "unsupported",
                  "fmt.Printf without a trailing newline is not "
                  "converted; use fmt.Println or end the format "
                  "with \\n")

    def pkg_strings(self, name, e, env, stmt):
        args = e["args"]
        simple = {
            "ToUpper": ("go_upper", 1, "string"),
            "ToLower": ("go_lower", 1, "string"),
            "TrimSpace": ("go_trim_space", 1, "string"),
            "Fields": ("go_fields", 1, "[]string"),
            "Contains": ("contains", 2, "bool"),
            "HasPrefix": ("starts_with", 2, "bool"),
            "HasSuffix": ("ends_with", 2, "bool"),
            "Index": ("index_of", 2, "int"),
            "LastIndex": ("last_index_of", 2, "int"),
            "Count": ("count", 2, "int"),
            "ReplaceAll": ("go_replace_all", 3, "string"),
            "TrimPrefix": ("strip_prefix", 2, "string"),
            "TrimSuffix": ("strip_suffix", 2, "string"),
        }
        if name in simple:
            fn, arity, ret = simple[name]
            if len(args) != arity:
                self.diag(e["line"], "syntax",
                          "strings.%s takes %d arguments"
                          % (name, arity))
            codes = self.arg_codes(e, env)
            for _, ty in codes:
                if ty != "string":
                    self.diag(e["line"], "type-mismatch",
                              "strings.%s needs string "
                              "arguments" % name)
            if fn.startswith("go_"):
                self.helpers.add(fn)
            return "%s(%s)" % (fn, ", ".join(
                c for c, _ in codes)), ret
        if name == "Repeat":
            if len(args) != 2:
                self.diag(e["line"], "syntax",
                          "strings.Repeat takes 2 arguments")
            codes = self.arg_codes(e, env)
            if codes[0][1] != "string":
                self.diag(e["line"], "type-mismatch",
                          "strings.Repeat needs (string, int)")
            count, _ = self.adapt_value(
                args[1], codes[1][0], codes[1][1], "int",
                e["line"], env)
            self.helpers.add("go_repeat")
            return "go_repeat(%s, %s)" % (codes[0][0],
                                          count), "string"
        if name == "Split":
            if len(args) != 2:
                self.diag(e["line"], "syntax",
                          "strings.Split takes 2 arguments")
            codes = self.arg_codes(e, env)
            if codes[0][1] != "string" or \
                    codes[1][1] != "string":
                self.diag(e["line"], "type-mismatch",
                          "strings.Split needs strings")
            self.helpers.add("go_split")
            return "go_split(%s, %s)" % (codes[0][0],
                                         codes[1][0]), \
                "[]string"
        if name == "Join":
            if len(args) != 2:
                self.diag(e["line"], "syntax",
                          "strings.Join takes 2 arguments")
            if args[0]["kind"] == "ident" and \
                    self._may_alias_global(env,
                                           args[0]["name"]) \
                    and self._may_call(args[1], env):
                self._refuse_reentrant(
                    e["line"], "strings.Join of %s with a "
                    "call in the separator" % args[0]["name"])
            codes = self.arg_codes(e, env)
            if codes[0][1] != "[]string" or \
                    codes[1][1] != "string":
                self.diag(e["line"], "type-mismatch",
                          "strings.Join needs ([]string, "
                          "string)")
            return "join(%s, %s)" % (codes[0][0], codes[1][0]), \
                "string"
        if name == "Replace":
            if len(args) != 4:
                self.diag(e["line"], "syntax",
                          "strings.Replace takes 4 arguments")
            codes = self.arg_codes(e, env)
            if [t for _, t in codes[:3]] != ["string"] * 3:
                self.diag(e["line"], "type-mismatch",
                          "strings.Replace needs (string, "
                          "string, string, int)")
            count, _ = self.adapt_value(
                args[3], codes[3][0], codes[3][1], "int",
                e["line"], env)
            self.helpers.add("go_replace_n")
            return "go_replace_n(%s)" % ", ".join(
                [c for c, _ in codes[:3]] + [count]), "string"
        if name == "Compare":
            if len(args) != 2:
                self.diag(e["line"], "syntax",
                          "strings.Compare takes 2 arguments")
            codes = self.arg_codes(e, env)
            if codes[0][1] != "string" or \
                    codes[1][1] != "string":
                self.diag(e["line"], "type-mismatch",
                          "strings.Compare needs strings")
            self.helpers.add("go_compare")
            return "go_compare(%s, %s)" % (codes[0][0],
                                           codes[1][0]), "int"
        if name == "Trim":
            self.diag(e["line"], "unsupported",
                      "strings.Trim (cutset) is not converted; "
                      "use TrimSpace")
        if name == "Builder":
            self.diag(e["line"], "unsupported",
                      "strings.Builder is a type; declare "
                      "var b strings.Builder")
        self.diag(e["line"], "unknown-call",
                  "strings.%s is not converted" % name)

    def pkg_strconv(self, name, e, env, stmt):
        if name == "Itoa":
            if len(e["args"]) != 1:
                self.diag(e["line"], "syntax",
                          "strconv.Itoa takes one argument")
            codes = self.arg_codes(e, env)
            code, _ = self.adapt_value(
                e["args"][0], codes[0][0], codes[0][1], "int",
                e["line"], env)
            return "str(%s)" % code, "string"
        if name == "Quote":
            if len(e["args"]) != 1:
                self.diag(e["line"], "syntax",
                          "strconv.Quote takes one argument")
            codes = self.arg_codes(e, env)
            if codes[0][1] != "string":
                self.diag(e["line"], "type-mismatch",
                          "strconv.Quote needs a string")
            self.helpers.add("go_quote")
            return "go_quote(%s)" % codes[0][0], "string"
        if name == "Atoi":
            self.diag(e["line"], "multiple-returns",
                      "strconv.Atoi returns (int, error); only "
                      "n, _ := strconv.Atoi(s) converts")
        if name == "ParseFloat":
            self.diag(e["line"], "multiple-returns",
                      "strconv.ParseFloat returns (float64, "
                      "error); not converted")
        if name == "FormatFloat":
            self.diag(e["line"], "unsupported",
                      "strconv.FormatFloat is not converted; "
                      "use fmt.Sprintf with %v or %f")
        self.diag(e["line"], "unknown-call",
                  "strconv.%s is not converted" % name)

    def pkg_sort(self, name, e, env, stmt):
        if len(e["args"]) != 1:
            self.diag(e["line"], "syntax",
                      "sort.%s takes one argument" % name)
        ty = self.type_of(e["args"][0], env)
        code, _ = self.expr(e["args"][0], env)
        if name == "Ints" and ty == "[]int":
            return "sort(%s)" % code, None
        if name == "Strings" and ty == "[]string":
            return "sort_strings(%s)" % code, None
        if name == "Float64s":
            self.diag(e["line"], "unsupported-type",
                      "[]float64 is not converted (Ache arrays "
                      "hold int or string)")
        if name in ("Slice", "Sort", "Search"):
            self.diag(e["line"], "unsupported",
                      "sort.%s is not converted" % name)
        self.diag(e["line"], "unknown-call",
                  "sort.%s is not converted" % name)

    def pkg_math(self, name, e, env, stmt):
        simple = {"Abs": ("abs", 1), "Sqrt": ("sqrt", 1),
                  "Floor": ("floor", 1), "Ceil": ("ceil", 1),
                  "Max": ("max", 2), "Min": ("min", 2),
                  "Trunc": ("trunc", 1), "Round": ("round", 1)}
        if name in simple:
            fn, arity = simple[name]
            if len(e["args"]) != arity:
                self.diag(e["line"], "syntax",
                          "math.%s takes %d arguments"
                          % (name, arity))
            codes = []
            for a in e["args"]:
                code, ty = self.expr(a, env)
                code, ty = self.adapt_value(
                    a, code, ty, "float", e["line"], env)
                codes.append(code)
            if name == "Round":
                # Go math.Round is half away from zero, like
                # Ache round; but -0.4 rounds to -0 in Go.
                pass
            return "%s(%s)" % (fn, ", ".join(codes)), "float"
        if name == "Pow":
            self.diag(e["line"], "unsupported",
                      "math.Pow is not converted (no Ache pow "
                      "builtin); multiply in a loop")
        self.diag(e["line"], "unknown-call",
                  "math.%s is not converted" % name)


def convert_go(source, name="library"):
    return Converter(source, name).run()
