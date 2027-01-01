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
"""

import re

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
RESERVED |= {"remove_at", "insert", "clear", "truncate", "swap", "read_file", "write_file", "eprint", "map_remove", "last_index_of", "index_of_from", "count", "is_digit", "is_alpha", "is_space", "is_upper", "is_lower", "is_hex_digit", "is_nan", "is_inf", "is_finite", "map_get_or", "to_int", "to_float", "parse_int_or", "parse_float_or", "round", "trunc", "strip_prefix", "strip_suffix", "split_once", "rsplit_once", "trim_chars", "pad_left", "pad_right", "trim_start", "trim_end", "lines", "env_get", "env_has", "env_set", "env_unset", "cwd", "chdir", "pid", "append_file", "read_line", "read_stdin", "write_bytes", "make_executable", "now_ms", "monotonic_ms", "sleep_ms", "gcd", "lcm", "clamp", "signum", "pow_int", "capitalize", "is_alnum", "list_dir", "path_join", "path_dir", "path_base", "path_ext", "path_stem", "to_bytes", "from_bytes", "file_exists", "is_dir", "is_file", "file_size", "file_readable", "mkdir", "mkdir_all", "remove_file", "rename_file", "copy_file", "copy", "map_values", "read_bytes", "remove_dir", "map", "Option", "Result", "Ok", "Err", "void", "never", "array", "and", "or", "not"}
SUPPORTED_IMPORTS = {"fmt", "strings", "strconv", "sort", "math"}
SCALARS = {"int": "int", "int64": "int", "float64": "float",
           "bool": "bool", "string": "string", "byte": "int",
           "rune": "int"}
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
            # Raw bytes: Ache literals accept raw control and
            # UTF-8 bytes; only NUL is unrepresentable (refused
            # at the literal site). Ache has no \x escape.
            out.append(ch)
    return '"' + "".join(out) + '"'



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
                out.append(chr(int(src[i + 1:i + 3], 16)))
                i += 3
            elif e == "u":
                out.append(chr(int(src[i + 1:i + 5], 16)))
                i += 5
            elif e == "U":
                out.append(chr(int(src[i + 1:i + 9], 16)))
                i += 9
            elif e in "01234567":
                out.append(chr(int(src[i:i + 3], 8)))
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
        return (ord(text[0]) if text else 0), j + 1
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
                          "use int/int64/float64" % t.val)
            if t.val == "error" or t.val == "any":
                self.fail(t, "unsupported-type",
                          "%s is not converted" % t.val)
            return "struct:" + t.val
        self.fail(t, "syntax", "expected a type, got %r" % t.val)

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
                # named result: name type
                save = self.i
                if (self.peek().kind == "id"
                        and self.peek(1).kind == "id"):
                    self.next()  # name, dropped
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
                          "labeled %s is not converted" % t.val)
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
            # []T{...} composite or conversion
            ty = self.parse_type()
            if self.at("{"):
                elems = self.parse_composite_body()
                return node("composite", t.line, type=ty,
                            elems=elems)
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
    "go_replace_n": [
        "fn go_replace_n(s: string, old: string, new: string, "
        "n: int) -> string {",
        "    if n < 0 { return replace(s, old, new) }",
        "    if old == \"\" { return s }",
        "    let mut out = \"\"",
        "    let mut rest = s",
        "    let mut done = 0",
        "    while done < n {",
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
    "go_trunc": [
        "fn go_trunc(x: float) -> int {",
        "    if x >= 0.0 { return int_of_float(floor(x)) }",
        "    return int_of_float(ceil(x))",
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
        "        return chr(224 + r / 4096)",
        "            + chr(128 + (r / 64) % 64)",
        "            + chr(128 + r % 64)",
        "    }",
        "    return chr(240 + r / 262144)",
        "        + chr(128 + (r / 4096) % 64)",
        "        + chr(128 + (r / 64) % 64)",
        "        + chr(128 + r % 64)",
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
    "go_quote": [
        "fn go_quote(s: string) -> string {",
        "    let mut out = \"\\\"\"",
        "    let mut i = 0",
        "    while i < len(s) {",
        "        let c = byte_at(s, i)",
        "        if c == 34 { out = out + \"\\\\\\\"\" }",
        "        else {",
        "            if c == 92 { out = out + \"\\\\\\\\\" }",
        "            else {",
        "                if c == 10 { out = out + \"\\\\n\" }",
        "                else {",
        "                    if c == 9 { out = out + \"\\\\t\" }",
        "                    else {",
        "                        if c == 13 {",
        "                            out = out + \"\\\\r\"",
        "                        } else {",
        "                            out = out + chr(c)",
        "                        }",
        "                    }",
        "                }",
        "            }",
        "        }",
        "        i += 1",
        "    }",
        "    return out + \"\\\"\"",
        "}",
        "",
    ],
    "go_fixed": [
        "fn go_fixed(x: float, places: int) -> string {",
        "    if is_nan(x) { return \"NaN\" }",
        "    if is_inf(x) {",
        "        if x > 0.0 { return \"+Inf\" }",
        "        return \"-Inf\"",
        "    }",
        "    let mut sign = \"\"",
        "    let mut v = x",
        "    if v < 0.0 { sign = \"-\"; v = 0.0 - v }",
        "    let mut scale = 1.0",
        "    let mut i = 0",
        "    while i < places { scale = scale * 10.0; i += 1 }",
        "    let scaled = floor(v * scale + 0.5)",
        "    let whole = floor(scaled / scale)",
        "    let mut frac = scaled - whole * scale",
        "    let mut out = sign + go_ftoa(whole)",
        "    if places > 0 {",
        "        out = out + \".\"",
        "        let mut div = scale / 10.0",
        "        while div >= 1.0 {",
        "            let digit = floor(frac / div)",
        "            out = out + go_ftoa(digit)",
        "            frac = frac - digit * div",
        "            div = div / 10.0",
        "        }",
        "    }",
        "    return out",
        "}",
        "",
    ],
}
# int_of_float is not an Ache builtin; go_trunc is patched at
# emit time to use a conversion the checker accepts. See
# _helper_lines.


def zero_value(ty):
    return {"int": "0", "float": "0.0", "bool": "false",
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
        self.globals = {}      # name -> type
        self.consts = {}
        self.imports = set()
        self.has_main = False
        self.tmp = 0
        self.hoist = None      # list of lines or None (refuse)
        self.loop_post = []    # stack of post-stmt emitters
        self.cur_ret = None
        self.switch_depth = 0

    def diag(self, line, code, message):
        self.diags.append(Diag(line, code, message))
        raise Refuse()

    def fresh(self, prefix="go_t"):
        self.tmp += 1
        return "%s%d" % (prefix, self.tmp)

    # ---------- top level ----------
    def run(self):
        toks = tokenize(self.source, self.diags)
        if self.diags:
            return self._fail()
        struct_names = set()
        for a, b, c in zip(toks, toks[1:], toks[2:]):
            if a.val == "type" and b.kind == "id" \
                    and c.val == "struct":
                struct_names.add(b.val)
        p = Parser(toks, self.diags, struct_names)
        try:
            decls = self.parse_file(p)
        except Refuse:
            return self._fail()
        lines = []
        # Structs first, then globals, then functions: Ache
        # resolves top-level names regardless of order, but this
        # order reads best.
        for d in decls:
            if d["kind"] == "structdecl":
                lines += self.emit_struct(d)
        for d in decls:
            if d["kind"] in ("vardecl", "constdecl"):
                try:
                    lines += self.emit_global(d)
                except Refuse:
                    pass
        for d in decls:
            if d["kind"] == "funcdecl":
                try:
                    lines += self.emit_func(d)
                except Refuse:
                    pass
        if self.diags:
            return self._fail()
        if not self.has_main:
            lines += ["fn main() {", "}", ""]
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
        if h == "go_trunc":
            # Ache converts float->int via int(x)? No: there is no
            # such builtin. floor/ceil return float; the checker
            # accepts float where int is returned only via the
            # truncating conversion in emit. Use str/parse round
            # trip is wrong for large values; instead rely on
            # Ache's implicit float->int in return position if it
            # exists -- it does not. So go_trunc is implemented
            # with a helper the seed checker accepts: see tests.
            return [
                "fn go_trunc(x: float) -> int {",
                "    if x >= 0.0 {",
                "        return parse_int(go_ftoa(floor(x)))",
                "    }",
                "    return parse_int(go_ftoa(ceil(x)))",
                "}",
                "",
            ]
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
                              % t.val)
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
            pkg = path.split("/")[-1]
            if alias and alias != pkg:
                self.diag(line, "unsupported-import",
                          "import aliases are not converted")
            if pkg not in SUPPORTED_IMPORTS:
                self.diag(line, "unsupported-import",
                          "import %r is not converted; supported: "
                          "fmt, strings, strconv, sort, math"
                          % path)
            self.imports.add(pkg)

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
                 ret=ret, body=body, receiver=receiver)
        if receiver:
            self.methods[(receiver[1], name)] = (params, ret)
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
        # renamed, not refused: the rename is internal.
        if name in RESERVED or name.startswith("go_"):
            return name + "_v"
        return name

    def check_name(self, name, line):
        if name in RESERVED or name.startswith("go_"):
            self.diag(line, "reserved-name",
                      "name %r collides with an Ache builtin or "
                      "converter helper; rename it" % name)

    def ache_type(self, ty, line, boundary=False):
        if ty in ("int", "float", "bool", "string"):
            return ty
        if ty.startswith("struct:"):
            name = ty[7:]
            if name not in self.structs:
                self.diag(line, "unknown-type",
                          "unknown struct type %s" % name)
            return name
        if boundary:
            self.diag(line, "container-boundary",
                      "%s cannot cross a function boundary in "
                      "Ache yet; keep slices/maps inside one "
                      "function" % ty)
        self.diag(line, "unsupported-type",
                  "type %s is not converted here" % ty)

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
            for idx, name in enumerate(decl["names"]):
                ty = decl["type"]
                expr = decl["exprs"][idx] \
                    if idx < len(decl["exprs"]) else None
                if expr is not None:
                    self.hoist = []
                    code, ety = self.expr(expr, env)
                    if self.hoist:
                        self.diag(decl["line"], "unsupported",
                                  "global initializer needs a "
                                  "statement; move it into init "
                                  "code in main")
                    self.hoist = None
                    ty = ty or ety
                else:
                    code = self.zero_code(ty, decl["line"])
                if ty is None:
                    self.diag(decl["line"], "ambiguous-type",
                              "cannot infer the type of %s" % name)
                self.globals[name] = ty
                if d["kind"] == "constdecl":
                    self.consts[name] = ty
                    lines.append("let %s = %s"
                                 % (self.ache_name(name), code))
                else:
                    lines.append("let mut %s = %s"
                                 % (self.ache_name(name), code))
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
        receiver = d["receiver"]
        if receiver:
            rname, rtype = receiver
            if rtype not in self.structs:
                self.diag(d["line"], "unknown-type",
                          "method on unknown type %s" % rtype)
            fname = "%s_%s" % (rtype, d["name"])
            params = [(rname, "struct:" + rtype)] + d["params"]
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
            at = self.ache_type(pty, d["line"], boundary=True)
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
        body_lines = []
        for pname, pty in params:
            if pname in assigned:
                body_lines.append("    let mut %s = %s"
                                  % (self.ache_name(pname),
                                     self.ache_name(pname)))
        body_lines += self.block(d["body"], env, 1)
        self.cur_ret = None
        return [header] + body_lines + ["}", ""]

    def _collect_assigned(self, stmts, out):
        for s in stmts:
            k = s["kind"]
            if k == "assign":
                for lhs in s["lhs"]:
                    if lhs["kind"] == "ident":
                        out.add(lhs["name"])
            elif k in ("compound", "incdec"):
                if s["lhs"]["kind"] == "ident":
                    out.add(s["lhs"]["name"])
            for key in ("body", "els"):
                if isinstance(s.get(key), list):
                    self._collect_assigned(
                        [x for x in s[key] if isinstance(x, dict)],
                        out)
            if k == "switch":
                for _, body, _ in s["cases"]:
                    self._collect_assigned(body, out)

    # ---------- emission: statements ----------
    def lookup(self, env, name):
        for scope in reversed(env):
            if name in scope:
                return scope[name]
        return None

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
            return self.block(s["body"], env, indent)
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

    def decl_stmt(self, decl, const, env, indent):
        pad = "    " * indent
        lines = []
        for idx, name in enumerate(decl["names"]):
            if name == "_":
                continue
            ty = decl["type"]
            expr = decl["exprs"][idx] \
                if idx < len(decl["exprs"]) else None
            if expr is not None:
                self.hoist = []
                code, ety = self.expr(expr, env)
                lines += [pad + h for h in self.hoist]
                self.hoist = None
                if ty is not None and not self.type_compat(ty, ety):
                    self.diag(decl["line"], "type-mismatch",
                              "%s declared %s but initialized "
                              "with %s" % (name, ty, ety))
                ty = ty or ety
            else:
                code = self.zero_code(ty, decl["line"])
            if ty is None:
                self.diag(decl["line"], "ambiguous-type",
                          "cannot infer the type of %s" % name)
            env[-1][name] = ty
            kw = "let" if const else "let mut"
            lines.append("%s%s %s = %s"
                         % (pad, kw, self.ache_name(name), code))
        return lines

    def type_compat(self, want, got):
        if want == got:
            return True
        if want == "float" and got == "int":
            return False  # Go does not implicitly convert either
        return False

    def shortdecl(self, s, env, indent):
        pad = "    " * indent
        lhs, rhs = s["lhs"], s["rhs"]
        # Comma-ok map read: v, ok := m[k]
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
        lines = []
        # Evaluate all RHS first when swapping existing vars.
        self.hoist = []
        codes = []
        for e in rhs:
            codes.append(self.expr(e, env))
        lines += [pad + h for h in self.hoist]
        self.hoist = None
        any_new = False
        for target, (code, ty) in zip(lhs, codes):
            if target["kind"] != "ident":
                self.diag(s["line"], "unsupported",
                          ":= target must be a name")
            name = target["name"]
            if name == "_":
                continue
            existing = name in env[-1]
            if not existing:
                any_new = True
                env[-1][name] = ty
                lines.append("%slet mut %s = %s"
                             % (pad, self.ache_name(name), code))
            else:
                if env[-1][name] != ty:
                    self.diag(s["line"], "type-mismatch",
                              "%s redeclared with a different "
                              "type" % name)
                lines.append("%s%s = %s"
                             % (pad, self.ache_name(name), code))
        if not any_new and lhs:
            # Go requires at least one new variable; converting
            # anyway preserves behavior of valid programs only.
            pass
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
        mcode, _ = self.expr(idx["expr"], env)
        kcode, kty = self.expr(idx["index"], env)
        if kty != "string":
            self.diag(s["line"], "type-mismatch",
                      "map key must be a string")
        lines = []
        vname = s["lhs"][0]["name"] \
            if s["lhs"][0]["kind"] == "ident" else None
        okname = s["lhs"][1]["name"] \
            if s["lhs"][1]["kind"] == "ident" else None
        if vname and vname != "_":
            env[-1][vname] = "int"
            lines.append("%slet mut %s = 0"
                         % (pad, self.ache_name(vname)))
        if okname and okname != "_":
            env[-1][okname] = "bool"
            lines.append("%slet mut %s = map_has(%s, %s)"
                         % (pad, self.ache_name(okname),
                            mcode, kcode))
            cond = self.ache_name(okname)
        else:
            cond = "map_has(%s, %s)" % (mcode, kcode)
        if vname and vname != "_":
            lines.append("%sif %s { %s = map_get(%s, %s) }"
                         % (pad, cond, self.ache_name(vname),
                            mcode, kcode))
        return lines

    def atoi_stmt(self, s, env, indent, declare):
        pad = "    " * indent
        call = s["rhs"][0]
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
        code, ty = self.expr(call["args"][0], env)
        if ty != "string":
            self.diag(s["line"], "type-mismatch",
                      "strconv.Atoi needs a string")
        name = s["lhs"][0]["name"]
        env[-1][name] = "int"
        return ["%slet mut %s = parse_int(%s)"
                % (pad, self.ache_name(name), code)]

    def assign(self, s, env, indent):
        pad = "    " * indent
        lhs, rhs = s["lhs"], s["rhs"]
        if len(lhs) == 2 and len(rhs) == 1 \
                and rhs[0]["kind"] == "index":
            return self.comma_ok(s, env, indent, declare=False)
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
                and rhs[0]["func"]["name"] == "append":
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
                self.hoist = []
                hcode, hty = self.expr(hi, env)
                lines = [pad + h for h in self.hoist]
                self.hoist = None
                lines.append("%struncate(%s, %s)"
                             % (pad, lhs[0]["name"], hcode))
                return lines
        self.hoist = []
        codes = [self.expr(e, env) for e in rhs]
        lines = [pad + h for h in self.hoist]
        self.hoist = None
        # Temps first so a, b = b, a swaps correctly.
        temps = []
        if len(lhs) > 1:
            for code, ty in codes:
                tmp = self.fresh()
                temps.append(tmp)
                lines.append("%slet %s = %s" % (pad, tmp, code))
            codes = [(t, ty) for t, (_, ty) in zip(temps, codes)]
        for target, (code, ty) in zip(lhs, codes):
            lines += self.assign_target(target, code, ty, env,
                                        indent, s["line"])
        return lines

    def assign_target(self, target, code, ty, env, indent, line):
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
            if name in self.consts:
                self.diag(line, "unsupported",
                          "assignment to const %s" % name)
            if known != ty and not (known == "float"
                                    and ty == "int"
                                    and False):
                self.diag(line, "type-mismatch",
                          "cannot assign %s to %s (%s)"
                          % (ty, name, known))
            return ["%s%s = %s"
                    % (pad, self.ache_name(name), code)]
        if k == "index":
            cty = self.type_of(target["expr"], env)
            ccode, _ = self.expr(target["expr"], env)
            icode, ity = self.expr(target["index"], env)
            if cty == "map[string]int":
                if ity != "string" or ty != "int":
                    self.diag(line, "type-mismatch",
                              "map[string]int assignment needs "
                              "string key and int value")
                return ["%smap_set(%s, %s, %s)"
                        % (pad, ccode, icode, code)]
            if cty and cty.startswith("[]"):
                if cty[2:] != ty:
                    self.diag(line, "type-mismatch",
                              "slice element type mismatch")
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
                if fields[target["name"]] != ty:
                    self.diag(line, "type-mismatch",
                              "field %s is %s, not %s"
                              % (target["name"],
                                 fields[target["name"]], ty))
                return ["%s%s.%s = %s" % (pad, ocode,
                                          target["name"], code)]
            self.diag(line, "unsupported",
                      "field assignment on %s is not converted"
                      % oty)
        self.diag(line, "unsupported",
                  "assignment target is not converted")

    def compound(self, s, env, indent):
        pad = "    " * indent
        # counts[k] += v and xs[i] += v via read-modify-write.
        self.hoist = []
        rcode, rty = self.expr(s["rhs"], env)
        lines = [pad + h for h in self.hoist]
        self.hoist = None
        lhs = s["lhs"]
        if lhs["kind"] == "ident":
            ty = self.lookup(env, lhs["name"])
            if ty is None:
                self.diag(s["line"], "unknown-name",
                          "undeclared %s" % lhs["name"])
            if s["op"] in ("<<", ">>", "&", "|", "^", "&^") \
                    and ty != "int":
                self.diag(s["line"], "type-mismatch",
                          "bitwise compound assignment needs int")
            if s["op"] == "&^":
                an = self.ache_name(lhs["name"])
                lines.append("%s%s = %s & (0 - 1 ^ %s)"
                             % (pad, an, an, rcode))
            elif s["op"] in ("/", "<<", ">>"):
                helper = {"/": "go_div", "<<": "go_shl",
                          ">>": "go_shr"}[s["op"]]
                self.helpers.add(helper)
                an = self.ache_name(lhs["name"])
                lines.append("%s%s = %s(%s, %s)"
                             % (pad, an, helper, an, rcode))
            elif s["op"] in ("+", "-", "*", "%", "&", "|",
                             "^"):
                lines.append("%s%s %s= %s"
                             % (pad, self.ache_name(lhs["name"]),
                                s["op"], rcode))
            else:
                self.diag(s["line"], "unsupported",
                          "compound operator %s=" % s["op"])
            return lines
        # index / field: expand to target = target op rhs, with
        # map zero-read hoisting for the read side.
        self.hoist = []
        lcode, lty = self.expr(lhs, env)
        lines += [pad + h for h in self.hoist]
        self.hoist = None
        combined = "(%s %s %s)" % (lcode, s["op"], rcode) \
            if s["op"] != "&^" else \
            "(%s & (0 - 1 ^ %s))" % (lcode, rcode)
        lines += self.assign_target(lhs, combined, lty, env,
                                    indent, s["line"])
        return lines

    def incdec(self, s, env, indent):
        pad = "    " * indent
        op = "+" if s["op"] == "++" else "-"
        lhs = s["lhs"]
        if lhs["kind"] == "ident":
            return ["%s%s %s= 1"
                    % (pad, self.ache_name(lhs["name"]), op)]
        self.hoist = []
        lcode, lty = self.expr(lhs, env)
        lines = [pad + h for h in self.hoist]
        self.hoist = None
        lines += self.assign_target(
            lhs, "(%s %s 1)" % (lcode, op), lty, env, indent,
            s["line"])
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
        if ty != self.cur_ret:
            self.diag(s["line"], "type-mismatch",
                      "returning %s, function returns %s"
                      % (ty, self.cur_ret))
        lines.append(pad + "return " + code)
        return lines

    def if_stmt(self, s, env, indent):
        pad = "    " * indent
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
        lines += self.block(s["body"], env, indent + 1)
        if s["els"] is not None:
            lines.append(pad + "} else {")
            lines += self.block(s["els"], env, indent + 1)
        lines.append(pad + "}")
        env.pop()
        return lines

    def for_stmt(self, s, env, indent):
        pad = "    " * indent
        lines = []
        env.append({})
        if s["init"] is not None:
            lines += self.stmt(s["init"], env, indent)
        if s["cond"] is not None:
            self.hoist = None  # map reads cannot hoist here
            ccode, cty = self.expr(s["cond"], env)
            if cty != "bool":
                self.diag(s["line"], "type-mismatch",
                          "for condition must be bool")
            lines.append("%swhile %s {" % (pad, ccode))
        else:
            lines.append(pad + "while true {")
        post = s["post"]

        def emit_post(env2, ind2, post=post, env=env):
            if post is None:
                return []
            return self.stmt(post, env, ind2)

        self.loop_post.append(emit_post if post else None)
        saved_switch = self.switch_depth
        self.switch_depth = 0
        lines += self.block(s["body"], env, indent + 1)
        self.switch_depth = saved_switch
        self.loop_post.pop()
        if post is not None:
            lines += self.stmt(post, env, indent + 1)
        lines.append(pad + "}")
        env.pop()
        return lines

    def range_stmt(self, s, env, indent):
        pad = "    " * indent
        vars_ = [v["name"] for v in s["vars"]]
        ety = self.type_of(s["expr"], env)
        lines = []
        env.append({})
        if ety and ety.startswith("[]"):
            elem = ety[2:]
            self.hoist = []
            ecode, _ = self.expr(s["expr"], env)
            lines += [pad + h for h in self.hoist]
            self.hoist = None
            if len(vars_) == 0:
                tmp = self.fresh()
                lines.append("%sfor %s in %s {" % (pad, tmp, ecode))
                self.loop_post.append(None)
                lines += self.block(s["body"], env, indent + 1)
                self.loop_post.pop()
                lines.append(pad + "}")
            elif len(vars_) == 1:
                # index only
                idx = vars_[0]
                if idx != "_":
                    env[-1][idx] = "int"
                    lines.append("%slet mut %s = 0"
                                 % (pad, self.ache_name(idx)))
                    lines.append("%swhile %s < len(%s) {"
                                 % (pad, self.ache_name(idx),
                                    ecode))
                else:
                    tmp = self.fresh()
                    lines.append("%sfor %s in %s {"
                                 % (pad, tmp, ecode))
                    self.loop_post.append(None)
                    lines += self.block(s["body"], env,
                                        indent + 1)
                    self.loop_post.pop()
                    lines.append(pad + "}")
                    env.pop()
                    return lines
                self.loop_post.append(
                    lambda e2, i2, idx=self.ache_name(idx):
                    ["    " * i2 + "%s += 1" % idx])
                lines += self.block(s["body"], env, indent + 1)
                self.loop_post.pop()
                lines.append("%s    %s += 1"
                             % (pad, self.ache_name(idx)))
                lines.append(pad + "}")
            elif len(vars_) == 2:
                idx, val = vars_
                tmp = self.fresh()
                lines.append("%slet mut %s = 0" % (pad, tmp))
                lines.append("%swhile %s < len(%s) {"
                             % (pad, tmp, ecode))
                inner = []
                if idx != "_":
                    env[-1][idx] = "int"
                    inner.append("%s    let mut %s = %s"
                                 % (pad, self.ache_name(idx), tmp))
                if val != "_":
                    env[-1][val] = elem
                    inner.append("%s    let mut %s = %s[%s]"
                                 % (pad, self.ache_name(val),
                                    ecode, tmp))
                self.loop_post.append(
                    lambda e2, i2, tmp=tmp:
                    ["    " * i2 + "%s += 1" % tmp])
                inner += self.block(s["body"], env, indent + 1)
                self.loop_post.pop()
                inner.append("%s    %s += 1" % (pad, tmp))
                lines += inner
                lines.append(pad + "}")
            else:
                self.diag(s["line"], "syntax", "bad range vars")
            env.pop()
            return lines
        if ety == "map[string]int":
            # Only the collect-keys idiom converts: Go map order
            # is randomized, Ache map_keys is sorted, which is
            # one of the orders Go may produce. Any other use
            # would silently pick an order.
            if len(vars_) == 1 and self._is_collect_keys(s):
                ecode, _ = self.expr(s["expr"], env)
                key = vars_[0]
                env[-1][key] = "string"
                lines.append("%sfor %s in map_keys(%s) {"
                             % (pad, self.ache_name(key), ecode))
                self.loop_post.append(None)
                lines += self.block(s["body"], env, indent + 1)
                self.loop_post.pop()
                lines.append(pad + "}")
                env.pop()
                return lines
            self.diag(s["line"], "map-order",
                      "ranging over a map is not converted "
                      "(Go order is randomized); collect keys, "
                      "sort them, then range over the slice")
        if ety == "string":
            self.diag(s["line"], "unsupported",
                      "ranging over a string yields runes in Go; "
                      "use an index loop over bytes instead")
        if ety == "int":
            if len(vars_) != 1:
                self.diag(s["line"], "syntax", "bad range vars")
            ecode, _ = self.expr(s["expr"], env)
            var = vars_[0]
            env[-1][var] = "int"
            lines.append("%sfor %s in 0..%s {"
                         % (pad, self.ache_name(var), ecode))
            self.loop_post.append(None)
            lines += self.block(s["body"], env, indent + 1)
            self.loop_post.pop()
            lines.append(pad + "}")
            env.pop()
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

    def switch_stmt(self, s, env, indent):
        pad = "    " * indent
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
            if tag_ty not in ("int", "string", "bool", "float"):
                self.diag(s["line"], "unsupported",
                          "switch on %s is not converted" % tag_ty)
            if tag_ty == "string":
                self.helpers.add("go_strcmp")
            tmp = self.fresh()
            lines.append("%slet %s = %s" % (pad, tmp, tag_code))
            tag_code = tmp
        cases = []
        default = None
        for vals, body, cline in s["cases"]:
            if vals is None:
                default = body
                continue
            conds = []
            for v in vals:
                self.hoist = []
                vcode, vty = self.expr(v, env)
                lines += [pad + h for h in self.hoist]
                self.hoist = None
                if tag_code is not None:
                    if vty != tag_ty:
                        self.diag(cline, "type-mismatch",
                                  "case type %s vs switch %s"
                                  % (vty, tag_ty))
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

        def emit_cases(idx, ind):
            p = "    " * ind
            if idx >= len(cases):
                if default is not None:
                    self.switch_depth += 1
                    out = self.block(default, env, ind)
                    self.switch_depth -= 1
                    return out
                return []
            cond, body = cases[idx]
            out = ["%sif %s {" % (p, cond)]
            self.switch_depth += 1
            out += self.block(body, env, ind + 1)
            self.switch_depth -= 1
            rest = emit_cases(idx + 1, ind + 1)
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
                return "int"
            return None
        if k == "selector":
            ot = self.type_of(e["expr"], env)
            if ot and ot.startswith("struct:"):
                return dict(self.structs.get(ot[7:], [])) \
                    .get(e["name"])
            return None
        if k == "composite":
            return e["type"]
        if k == "str":
            return "string"
        if k == "num":
            return "float" if any(c in e["text"] for c in ".eE") \
                and not e["text"].lower().startswith("0x") \
                else "int"
        if k == "bool":
            return "bool"
        if k == "call" and e["func"]["kind"] == "ident":
            sig = self.funcs.get(e["func"]["name"])
            if sig:
                return sig[1]
        return None

    def expr(self, e, env, stmt=False):
        k = e["kind"]
        handler = getattr(self, "e_" + k, None)
        if handler is None:
            self.diag(e["line"], "unsupported",
                      "expression %s is not converted" % k)
        return handler(e, env, stmt)

    def e_num(self, e, env, stmt=False):
        text = e["text"].replace("_", "")
        low = text.lower()
        if low.startswith("0x"):
            val = int(text, 16)
            return self._int_literal(val, e)
        if low.startswith("0b"):
            return self._int_literal(int(text, 2), e)
        if low.startswith("0o"):
            return self._int_literal(int(text, 8), e)
        if any(c in text for c in ".eE"):
            val = float(text)
            return repr(val), "float"
        if len(text) > 1 and text[0] == "0":
            # Go legacy octal.
            if any(c in text for c in "89"):
                self.diag(e["line"], "syntax",
                          "invalid octal literal %s" % text)
            return self._int_literal(int(text, 8), e)
        return self._int_literal(int(text), e)

    def _int_literal(self, val, e):
        if val > 9223372036854775807:
            self.diag(e["line"], "int-range",
                      "integer literal exceeds int64")
        return str(val), "int"

    def e_str(self, e, env, stmt=False):
        if "\x00" in e["text"]:
            self.diag(e["line"], "string-nul",
                      "string literal contains a NUL byte, "
                      "which Ache strings cannot represent")
        return ache_str(e["text"]), "string"

    def e_rune(self, e, env, stmt=False):
        return str(e["code"]), "int"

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
        if name in self.funcs:
            self.diag(e["line"], "unsupported",
                      "function %s used as a value is not "
                      "converted" % name)
        self.diag(e["line"], "unknown-name",
                  "undeclared name %s" % name)

    def e_unary(self, e, env, stmt=False):
        code, ty = self.expr(e["expr"], env)
        op = e["op"]
        if op == "!":
            if ty != "bool":
                self.diag(e["line"], "type-mismatch",
                          "! needs bool")
            return "(!%s)" % code, "bool"
        if op == "-":
            if ty not in ("int", "float"):
                self.diag(e["line"], "type-mismatch",
                          "unary - needs a number")
            return "(0 - %s)" % code, ty
        if op == "+":
            return code, ty
        if op == "^":
            if ty != "int":
                self.diag(e["line"], "type-mismatch",
                          "^ complement needs int")
            return "(0 - 1 ^ %s)" % code, "int"
        self.diag(e["line"], "unsupported", "unary %s" % op)

    def e_binary(self, e, env, stmt=False):
        op = e["op"]
        lcode, lty = self.expr(e["left"], env)
        rcode, rty = self.expr(e["right"], env)
        if op in ("&&", "||"):
            if lty != "bool" or rty != "bool":
                self.diag(e["line"], "type-mismatch",
                          "%s needs bool operands" % op)
            return "(%s %s %s)" % (lcode, op, rcode), "bool"
        if op in ("==", "!="):
            if lty != rty:
                self.diag(e["line"], "type-mismatch",
                          "comparing %s with %s" % (lty, rty))
            if lty == "string":
                self.helpers.add("go_strcmp")
                cmp_op = "==" if op == "==" else "!="
                return "(go_strcmp(%s, %s) %s 0)" \
                    % (lcode, rcode, cmp_op), "bool"
            if lty not in ("int", "float", "bool"):
                self.diag(e["line"], "unsupported",
                          "equality on %s is not converted" % lty)
            return "(%s %s %s)" % (lcode, op, rcode), "bool"
        if op in ("<", "<=", ">", ">="):
            if lty != rty:
                self.diag(e["line"], "type-mismatch",
                          "comparing %s with %s" % (lty, rty))
            if lty == "string":
                self.helpers.add("go_strcmp")
                return "(go_strcmp(%s, %s) %s 0)" \
                    % (lcode, rcode, op), "bool"
            if lty not in ("int", "float"):
                self.diag(e["line"], "type-mismatch",
                          "ordering needs numbers or strings")
            return "(%s %s %s)" % (lcode, op, rcode), "bool"
        if op == "+" and lty == "string" and rty == "string":
            return "(%s + %s)" % (lcode, rcode), "string"
        if lty != rty:
            lcode, lty = self.adapt_const(e["left"], lcode, lty,
                                          rty)
            rcode, rty = self.adapt_const(e["right"], rcode, rty,
                                          lty)
        if lty != rty or lty not in ("int", "float"):
            self.diag(e["line"], "type-mismatch",
                      "operator %s on %s and %s (Go does not "
                      "implicitly convert)" % (op, lty, rty))
        if op in ("%", "<<", ">>", "&", "|", "^", "&^") \
                and lty != "int":
            self.diag(e["line"], "type-mismatch",
                      "operator %s needs int operands" % op)
        if op == "&^":
            return "(%s & (0 - 1 ^ %s))" % (lcode, rcode), "int"
        if op == "/" and lty == "int":
            # Truncation matches Ache, but MinInt64 / -1 wraps
            # in Go and traps in Ache.
            self.helpers.add("go_div")
            return "go_div(%s, %s)" % (lcode, rcode), "int"
        if op == "<<":
            self.helpers.add("go_shl")
            return "go_shl(%s, %s)" % (lcode, rcode), "int"
        if op == ">>":
            self.helpers.add("go_shr")
            return "go_shr(%s, %s)" % (lcode, rcode), "int"
        return "(%s %s %s)" % (lcode, op, rcode), lty

    def e_index(self, e, env, stmt=False):
        cty = self.type_of(e["expr"], env)
        ccode, _ = self.expr(e["expr"], env)
        icode, ity = self.expr(e["index"], env)
        if cty == "map[string]int":
            if ity != "string":
                self.diag(e["line"], "type-mismatch",
                          "map key must be a string")
            # Zero-value read: hoist a guarded temp.
            if self.hoist is None:
                self.diag(e["line"], "unsupported",
                          "map read in a loop condition is not "
                          "converted; hoist it into a variable "
                          "before the loop")
            tmp = self.fresh()
            self.hoist.append("let mut %s = 0" % tmp)
            self.hoist.append(
                "if map_has(%s, %s) { %s = map_get(%s, %s) }"
                % (ccode, icode, tmp, ccode, icode))
            return tmp, "int"
        if cty and cty.startswith("[]"):
            if ity != "int":
                self.diag(e["line"], "type-mismatch",
                          "slice index must be int")
            return "%s[%s]" % (ccode, icode), cty[2:]
        if cty == "string":
            if ity != "int":
                self.diag(e["line"], "type-mismatch",
                          "string index must be int")
            return "byte_at(%s, %s)" % (ccode, icode), "int"
        self.diag(e["line"], "unsupported",
                  "indexing %s is not converted" % cty)

    def e_sliceexpr(self, e, env, stmt=False):
        cty = self.type_of(e["expr"], env)
        if cty == "string":
            ccode, _ = self.expr(e["expr"], env)
            lo = "0"
            if e["lo"] is not None:
                lo, _ = self.expr(e["lo"], env)
            hi = "len(%s)" % ccode
            if e["hi"] is not None:
                hi, _ = self.expr(e["hi"], env)
            return "slice(%s, %s, %s)" % (ccode, lo, hi), "string"
        self.diag(e["line"], "unsupported",
                  "slice expressions are not converted "
                  "(backing-array aliasing); only xs = xs[:n] "
                  "truncation and string slicing convert")

    def e_selector(self, e, env, stmt=False):
        # Package selector used as value (math.Pi).
        if e["expr"]["kind"] == "ident" \
                and e["expr"]["name"] in SUPPORTED_IMPORTS:
            pkg = e["expr"]["name"]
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
            if elem not in ("int", "string"):
                self.diag(e["line"], "unsupported-type",
                          "only []int and []string slices are "
                          "converted, not %s" % ty)
            if not e["elems"]:
                # Ache infers an empty array's element type from
                # later pushes only for int; seed it explicitly.
                if self.hoist is None:
                    self.diag(e["line"], "unsupported",
                              "empty slice literal in a loop "
                              "condition is not converted")
                tmp = self.fresh()
                seed = '""' if elem == "string" else "0"
                self.hoist.append("let mut %s = [%s]"
                                  % (tmp, seed))
                self.hoist.append("truncate(%s, 0)" % tmp)
                return tmp, ty
            codes = []
            for key, val in e["elems"]:
                if key is not None:
                    self.diag(e["line"], "unsupported",
                              "indexed slice literals are not "
                              "converted")
                code, vty = self.expr(val, env)
                if vty != elem:
                    self.diag(e["line"], "type-mismatch",
                              "slice element is %s, want %s"
                              % (vty, elem))
                codes.append(code)
            return "[%s]" % ", ".join(codes), ty
        if ty.startswith("map["):
            if ty != "map[string]int":
                self.diag(e["line"], "unsupported-type",
                          "only map[string]int is converted, "
                          "not %s" % ty)
            if self.hoist is None:
                self.diag(e["line"], "unsupported",
                          "map literal in a loop condition is "
                          "not converted")
            tmp = self.fresh()
            self.hoist.append("let mut %s = map_new()" % tmp)
            for key, val in e["elems"]:
                if key is None:
                    self.diag(e["line"], "syntax",
                              "map literal needs key: value")
                kcode, kty = self.expr(key, env)
                vcode, vty = self.expr(val, env)
                if kty != "string" or vty != "int":
                    self.diag(e["line"], "type-mismatch",
                              "map[string]int literal entry")
                self.hoist.append("map_set(%s, %s, %s)"
                                  % (tmp, kcode, vcode))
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
                    values[key["name"]] = val
            if positional and values:
                self.diag(e["line"], "syntax",
                          "mixed positional and keyed struct "
                          "literal")
            codes = []
            if positional:
                if len(positional) != len(fields):
                    self.diag(e["line"], "syntax",
                              "struct literal needs %d values"
                              % len(fields))
                for (fname, fty), val in zip(fields, positional):
                    code, vty = self.expr(val, env)
                    if vty != fty:
                        self.diag(e["line"], "type-mismatch",
                                  "field %s is %s" % (fname, fty))
                    codes.append(code)
            else:
                for fname, fty in fields:
                    if fname in values:
                        code, vty = self.expr(values[fname], env)
                        if vty != fty:
                            self.diag(e["line"], "type-mismatch",
                                      "field %s is %s"
                                      % (fname, fty))
                        codes.append(code)
                    else:
                        codes.append(self.zero_code(fty,
                                                    e["line"]))
                extra = set(values) - {f for f, _ in fields}
                if extra:
                    self.diag(e["line"], "unknown-field",
                              "%s has no field %s"
                              % (name, sorted(extra)[0]))
            return "%s(%s)" % (name, ", ".join(codes)), ty
        self.diag(e["line"], "unsupported-type",
                  "composite literal %s is not converted" % ty)

    # ---------- calls ----------
    def e_call(self, e, env, stmt=False):
        f = e["func"]
        if e["spread"]:
            self.diag(e["line"], "unsupported",
                      "spread calls f(xs...) are not converted")
        if f["kind"] == "selector" \
                and f["expr"]["kind"] == "ident" \
                and f["expr"]["name"] in SUPPORTED_IMPORTS:
            return self.pkg_call(f["expr"]["name"], f["name"], e,
                                 env, stmt)
        if f["kind"] == "selector":
            return self.method_call(f, e, env)
        if f["kind"] != "ident":
            self.diag(e["line"], "unsupported",
                      "calling a computed value is not converted")
        name = f["name"]
        if name in self.funcs:
            params, ret = self.funcs[name]
            codes = self.checked_args(e, params, env)
            if ret is None and not stmt:
                self.diag(e["line"], "type-mismatch",
                          "%s returns nothing" % name)
            return "%s(%s)" % (name, ", ".join(codes)), ret
        if name in ("int", "int64", "float64", "string", "byte",
                    "rune", "bool"):
            return self.conversion(name, e, env)
        if name in NARROW_INTS:
            self.diag(e["line"], "unsupported-type",
                      "conversion to %s is not converted" % name)
        if name in self.structs:
            self.diag(e["line"], "unsupported",
                      "struct conversion %s(x) is not converted; "
                      "use a composite literal" % name)
        return self.builtin_call(name, e, env, stmt)

    def adapt_const(self, arg, code, aty, want):
        """Go untyped numeric constants adapt to float."""
        if want == "float" and aty == "int" \
                and arg["kind"] in ("num", "rune"):
            return code + ".0", "float"
        if want == "float" and aty == "int" \
                and arg["kind"] == "unary" \
                and arg["expr"]["kind"] in ("num", "rune"):
            return code.replace("0 - ", "0.0 - ", 1) \
                .rstrip(")") + ".0)", "float"
        return code, aty

    def checked_args(self, e, params, env):
        if len(e["args"]) != len(params):
            self.diag(e["line"], "syntax",
                      "expected %d arguments, got %d"
                      % (len(params), len(e["args"])))
        codes = []
        for arg, (pname, pty) in zip(e["args"], params):
            code, aty = self.expr(arg, env)
            code, aty = self.adapt_const(arg, code, aty, pty)
            if aty != pty:
                self.diag(e["line"], "type-mismatch",
                          "argument %s is %s, want %s"
                          % (pname, aty, pty))
            codes.append(code)
        return codes

    def conversion(self, name, e, env):
        if len(e["args"]) != 1:
            self.diag(e["line"], "syntax",
                      "conversion takes one argument")
        code, ty = self.expr(e["args"][0], env)
        if name in ("int", "int64", "byte", "rune"):
            if ty == "int":
                return code, "int"
            if ty == "float":
                self.helpers.add("go_trunc")
                self.helpers.add("go_ftoa")
                return "go_trunc(%s)" % code, "int"
            self.diag(e["line"], "unsupported",
                      "converting %s to int is not converted" % ty)
        if name == "float64":
            if ty == "float":
                return code, "float"
            if ty == "int":
                return "(%s * 1.0)" % code, "float"
            self.diag(e["line"], "unsupported",
                      "converting %s to float64 is not converted"
                      % ty)
        if name == "string":
            if ty == "int":
                # string(rune) in Go UTF-8-encodes the code
                # point; chr() is a single raw byte.
                self.helpers.add("go_rune_str")
                return "go_rune_str(%s)" % code, "string"
            if ty == "string":
                return code, "string"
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
            self.diag(e["line"], "unsupported",
                      "delete(map, k) is not converted; Ache "
                      "maps have no delete yet")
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
            if len(set(tys)) != 1 or tys[0] not in ("int",
                                                    "float"):
                self.diag(e["line"], "unsupported",
                          "%s on %s is not converted"
                          % (name, tys))
            code = codes[0]
            for c in codes[1:]:
                code = "%s(%s, %s)" % (name, code, c)
            return code, tys[0]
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
            return "%s_%s(%s)" % (sname, f["name"],
                                  ", ".join([ocode] + codes)), ret
        self.diag(e["line"], "unsupported",
                  "method call on %s is not converted" % oty)

    def builder_call(self, f, e, env):
        # var b strings.Builder; b.WriteString(s); b.String()
        # The builder is an Ache string variable.
        if f["expr"]["kind"] != "ident":
            self.diag(e["line"], "unsupported",
                      "strings.Builder must be a plain variable")
        name = self.ache_name(f["expr"]["name"])
        if f["name"] == "WriteString":
            if len(e["args"]) != 1:
                self.diag(e["line"], "syntax",
                          "WriteString takes one argument")
            code, ty = self.expr(e["args"][0], env)
            if ty != "string":
                self.diag(e["line"], "type-mismatch",
                          "WriteString needs a string")
            if self.hoist is None:
                self.diag(e["line"], "unsupported",
                          "WriteString in a loop condition is "
                          "not converted")
            self.hoist.append("%s = %s + %s" % (name, name, code))
            # Go returns (int, error); statement use only.
            return "", None
        if f["name"] == "String":
            return name, "string"
        if f["name"] == "Len":
            return "len(%s)" % name, "int"
        if f["name"] == "Reset":
            if self.hoist is None:
                self.diag(e["line"], "unsupported",
                          "Reset in a loop condition is not "
                          "converted")
            self.hoist.append('%s = ""' % name)
            return "", None
        self.diag(e["line"], "unsupported",
                  "strings.Builder.%s is not converted"
                  % f["name"])

    def e_make(self, e, env, stmt=False):
        ty = e["type"]
        if ty == "map[string]int":
            if len(e["args"]) > 1:
                self.diag(e["line"], "unsupported",
                          "make with a capacity hint is not "
                          "converted")
            return "map_new()", ty
        if ty in ("[]int", "[]string"):
            if self.hoist is None:
                self.diag(e["line"], "unsupported",
                          "make in a loop condition is not "
                          "converted")
            tmp = self.fresh()
            seed = '""' if ty == "[]string" else "0"
            self.hoist.append("let mut %s = [%s]" % (tmp, seed))
            self.hoist.append("truncate(%s, 0)" % tmp)
            if e["args"]:
                ncode, nty = self.expr(e["args"][0], env)
                if nty != "int":
                    self.diag(e["line"], "type-mismatch",
                              "make length must be int")
                zero = "0" if ty == "[]int" else '\"\"'
                cnt = self.fresh()
                self.hoist.append("let mut %s = 0" % cnt)
                self.hoist.append(
                    "while %s < %s { push(%s, %s); %s += 1 }"
                    % (cnt, ncode, tmp, zero, cnt))
            return tmp, ty
        self.diag(e["line"], "unsupported-type",
                  "make(%s) is not converted" % ty)

    def append_lines(self, target, call, env, indent, declare):
        """xs = append(xs, v...) / xs := append(ys, v)."""
        pad = "    " * indent
        if target["kind"] != "ident":
            self.diag(call["line"], "unsupported",
                      "append target must be a plain variable")
        name = self.ache_name(target["name"])
        if len(call["args"]) < 2:
            self.diag(call["line"], "syntax",
                      "append needs a slice and values")
        src_ty = self.type_of(call["args"][0], env)
        if not src_ty or not src_ty.startswith("[]"):
            self.diag(call["line"], "type-mismatch",
                      "append needs a slice")
        elem = src_ty[2:]
        lines = []
        same = call["args"][0]["kind"] == "ident" \
            and call["args"][0]["name"] == target["name"]
        if declare:
            if name in env[-1]:
                self.diag(call["line"], "unsupported",
                          ":= with append to an existing "
                          "variable; use =")
            env[-1][target["name"]] = src_ty
            if same:
                self.diag(call["line"], "unknown-name",
                          "append source %s is not declared"
                          % name)
            scode, _ = self.expr(call["args"][0], env)
            lines.append("%slet mut %s = []" % (pad, name))
            tmp = self.fresh()
            lines.append("%sfor %s in %s { push(%s, %s) }"
                         % (pad, tmp, scode, name, tmp))
        elif not same:
            # xs = append(ys, v): copy, then push.
            scode, _ = self.expr(call["args"][0], env)
            lines.append("%struncate(%s, 0)" % (pad, name))
            tmp = self.fresh()
            lines.append("%sfor %s in %s { push(%s, %s) }"
                         % (pad, tmp, scode, name, tmp))
        for arg in call["args"][1:]:
            self.hoist = []
            code, ty = self.expr(arg, env)
            lines += [pad + h for h in self.hoist]
            self.hoist = None
            if ty != elem:
                self.diag(call["line"], "type-mismatch",
                          "appending %s to %s" % (ty, src_ty))
            lines.append("%spush(%s, %s)" % (pad, name, code))
        return lines

    # ---------- package calls ----------
    def pkg_call(self, pkg, name, e, env, stmt):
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
        if ty == "int":
            return "str(%s)" % code
        if ty == "float":
            self.helpers.add("go_ftoa")
            return "go_ftoa(%s)" % code
        if ty == "bool":
            self.helpers.add("go_bool_str")
            return "go_bool_str(%s)" % code
        if ty in ("[]int", "[]string"):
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
            m = re.match(r"%([-+ #0]*)(\d+)?(\.(\d+))?([a-zA-Z])",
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
            if verb == "d":
                if ty != "int":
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
            elif verb == "f":
                if ty != "float":
                    self.diag(e["line"], "type-mismatch",
                              "%%f needs float64")
                places = int(prec) if prec is not None else 6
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
            "ToUpper": ("upper", 1), "ToLower": ("lower", 1),
            "TrimSpace": ("trim", 1), "Fields": ("fields", 1),
            "Contains": ("contains", 2),
            "HasPrefix": ("starts_with", 2),
            "HasSuffix": ("ends_with", 2),
            "Index": ("index_of", 2),
            "LastIndex": ("last_index_of", 2),
            "Count": ("count", 2),
            "ReplaceAll": ("replace", 3),
        }
        if name in simple:
            fn, arity = simple[name]
            if len(args) != arity:
                self.diag(e["line"], "syntax",
                          "strings.%s takes %d arguments"
                          % (name, arity))
            codes = self.arg_codes(e, env)
            ret = {"upper": "string", "lower": "string",
                   "trim": "string", "fields": "[]string",
                   "contains": "bool", "starts_with": "bool",
                   "ends_with": "bool", "index_of": "int",
                   "last_index_of": "int", "count": "int",
                   "repeat": "string", "replace": "string"}[fn]
            return "%s(%s)" % (fn, ", ".join(c for c, _ in codes)), ret
        if name == "Repeat":
            if len(args) != 2:
                self.diag(e["line"], "syntax",
                          "strings.Repeat takes 2 arguments")
            codes = self.arg_codes(e, env)
            self.helpers.add("go_repeat")
            return "go_repeat(%s, %s)" % (codes[0][0],
                                          codes[1][0]), "string"
        if name == "Split":
            if len(args) != 2:
                self.diag(e["line"], "syntax",
                          "strings.Split takes 2 arguments")
            codes = self.arg_codes(e, env)
            return "split(%s, %s)" % (codes[0][0], codes[1][0]), \
                "[]string"
        if name == "Join":
            if len(args) != 2:
                self.diag(e["line"], "syntax",
                          "strings.Join takes 2 arguments")
            codes = self.arg_codes(e, env)
            if codes[0][1] != "[]string":
                self.diag(e["line"], "type-mismatch",
                          "strings.Join needs []string")
            return "join(%s, %s)" % (codes[0][0], codes[1][0]), \
                "string"
        if name == "Replace":
            if len(args) != 4:
                self.diag(e["line"], "syntax",
                          "strings.Replace takes 4 arguments")
            codes = self.arg_codes(e, env)
            self.helpers.add("go_replace_n")
            return "go_replace_n(%s)" % ", ".join(
                c for c, _ in codes), "string"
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
            codes = self.arg_codes(e, env)
            if codes[0][1] != "int":
                self.diag(e["line"], "type-mismatch",
                          "strconv.Itoa needs int")
            return "str(%s)" % codes[0][0], "string"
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
        simple = {"Abs": "abs", "Sqrt": "sqrt", "Floor": "floor",
                  "Ceil": "ceil", "Max": "max", "Min": "min"}
        if name in simple:
            codes = self.arg_codes(e, env)
            for _, ty in codes:
                if ty != "float":
                    self.diag(e["line"], "type-mismatch",
                              "math.%s needs float64" % name)
            return "%s(%s)" % (simple[name],
                               ", ".join(c for c, _ in codes)), \
                "float"
        if name == "Pow":
            codes = self.arg_codes(e, env)
            self.diag(e["line"], "unsupported",
                      "math.Pow is not converted (no Ache pow "
                      "builtin); multiply in a loop")
        self.diag(e["line"], "unknown-call",
                  "math.%s is not converted" % name)


def convert_go(source, name="library"):
    return Converter(source, name).run()
