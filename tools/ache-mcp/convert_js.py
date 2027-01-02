"""JavaScript -> Ache conversion engine.

Implementation behind the MCP ``convert_library`` tool for
``language: "javascript"`` (see docs/mcp.md). Same contract as the
Python converter in convert.py: convert what is provably equivalent,
refuse the rest with a per-line diagnostic, never emit silently
wrong code.

JavaScript has one number type; Ache has int and float. The
converter infers int vs float from literal shape and usage evidence
(integer literals, %, array indices and Math.floor-style results are
int evidence; fractional/exponent literals and / are float evidence)
and refuses when the evidence does not settle it. Loose equality,
truthiness of unknown values, objects, classes, closures, async and
the rest of the dynamic surface are refused, not approximated.
"""

from convert import BUILTINS, RESERVED, Diag, Refuse, ache_str

KEYWORDS = {
    "function", "return", "if", "else", "while", "for", "of", "in",
    "break", "continue", "let", "const", "var", "true", "false",
    "null", "undefined", "new", "typeof", "instanceof", "delete",
    "void", "class", "extends", "import", "export", "from", "async",
    "await", "yield", "try", "catch", "finally", "throw", "switch",
    "case", "default", "do", "this", "super", "static",
}
# Contextual keywords that are ordinary identifiers in the
# supported subset (get/set are not keywords at all here).
IDENT_KWS = {"of", "in", "async", "static", "yield", "await",
             "let", "from", "get", "set"}
# Constructs refused at parse time with a named diagnostic.
REFUSED_KEYWORDS = {
    "class": "classes are not converted; use plain functions and "
             "scalar values, or convert a Python-style class first",
    "import": "imports are not converted; inline the dependency or "
              "convert it as its own library first",
    "export": "exports are not converted; the converted file is a "
              "standalone Ache program/library",
    "async": "async functions are not converted",
    "await": "await is not converted",
    "yield": "generators are not converted",
    "try": "try/catch is not converted; Ache traps on the errors "
           "JS would throw, so guard explicitly instead",
    "throw": "throw is not converted",
    "switch": "switch is not converted; rewrite as if/else chains",
    "new": "new is not converted; objects/classes are unsupported",
    "this": "this is not converted; objects are unsupported",
    "typeof": "typeof is not converted; types are settled at "
              "conversion time or the conversion is refused",
    "instanceof": "instanceof is not converted",
    "delete": "delete is not converted",
    "void": "void is not converted",
    "var": "var is not converted (hoisting); use let or const",
}
OPERATORS = [
    "===", "!==", "...", "**=", "?.", "??", "=>", "==", "!=", "<=",
    ">=", "&&", "||", "++", "--", "+=", "-=", "*=", "/=", "%=",
    "**", "<<", ">>", "&=", "|=", "^=",
    "+", "-", "*", "/", "%", "<", ">", "=", "!", "~", "&", "|", "^",
    "?", ":", ".", ",", ";", "(", ")", "[", "]", "{", "}",
]


class Tok:
    __slots__ = ("kind", "value", "line", "extra")

    def __init__(self, kind, value, line, extra=None):
        self.kind = kind      # num, str, tpl, id, kw, op, regex, eof
        self.value = value
        self.line = line
        self.extra = extra    # num: is_float; tpl: parts


def _combine_surrogates(text, line):
    out = []
    i = 0
    while i < len(text):
        c = ord(text[i])
        if 0xD800 <= c <= 0xDBFF:
            if i + 1 < len(text) and \
                    0xDC00 <= ord(text[i + 1]) <= 0xDFFF:
                out.append(chr(0x10000 + ((c - 0xD800) << 10)
                               + (ord(text[i + 1]) - 0xDC00)))
                i += 2
                continue
            raise RefuseDiag(line, "unsupported",
                             "lone surrogate in string literal "
                             "cannot be represented in Ache")
        if 0xDC00 <= c <= 0xDFFF:
            raise RefuseDiag(line, "unsupported",
                             "lone surrogate in string literal "
                             "cannot be represented in Ache")
        if c == 0:
            raise RefuseDiag(line, "unsupported",
                             "NUL character in string literal "
                             "cannot be represented in Ache")
        out.append(text[i])
        i += 1
    return "".join(out)


def _decode_escape(source, i, line):
    """source[i] is the char after backslash. Returns (text, next_i)."""
    n = len(source)
    esc = source[i]
    simple = {"n": "\n", "t": "\t", "r": "\r", "b": "\b",
              "f": "\f", "v": "\v", "\\": "\\", "'": "'",
              '"': '"', "`": "`", "/": "/", "$": "$"}
    if esc in simple:
        return simple[esc], i + 1
    if esc == "0":
        if i + 1 < n and source[i + 1].isdigit():
            raise RefuseDiag(line, "syntax",
                             "legacy octal escapes are not "
                             "converted")
        return "\0", i + 1
    if esc.isdigit():
        raise RefuseDiag(line, "syntax",
                         "legacy octal escapes are not converted")
    if esc == "x":
        try:
            return chr(int(source[i + 1:i + 3], 16)), i + 3
        except ValueError:
            raise RefuseDiag(line, "syntax", "bad \\x escape")
    if esc == "u":
        if i + 1 < n and source[i + 1] == "{":
            end = source.find("}", i)
            if end < 0:
                raise RefuseDiag(line, "syntax", "bad \\u escape")
            try:
                return chr(int(source[i + 2:end], 16)), end + 1
            except (ValueError, OverflowError):
                raise RefuseDiag(line, "syntax", "bad \\u escape")
        try:
            return chr(int(source[i + 1:i + 5], 16)), i + 5
        except ValueError:
            raise RefuseDiag(line, "syntax", "bad \\u escape")
    if esc == "\n":
        return "", i + 1
    if esc == "\r":
        j = i + 1
        if j < n and source[j] == "\n":
            j += 1
        return "", j
    return esc, i + 1


def ache_str_js(text):
    """Ache string literal; control chars become chr(n) segments
    because the Ache lexer only accepts \\n \\t \\r \\\\ \\".
    """
    parts = []
    buf = []
    for ch in text:
        if ord(ch) < 0x20 and ch not in "\n\t\r" or \
                ord(ch) == 0x7f:
            if buf:
                parts.append(ache_str("".join(buf)))
                buf = []
            parts.append("chr(%d)" % ord(ch))
        else:
            buf.append(ch)
    if buf or not parts:
        parts.append(ache_str("".join(buf)))
    if len(parts) == 1:
        return parts[0]
    return "(" + " + ".join(parts) + ")"


def tokenize(source, line0=1):
    toks = []
    i, line, n = 0, line0, len(source)
    prev = None  # previous token, for regex-vs-division

    def err(msg, ln=None):
        raise RefuseDiag(ln or line, "syntax", msg)

    while i < n:
        c = source[i]
        if c in " \t\r":
            i += 1
            continue
        if c == "\n":
            line += 1
            i += 1
            continue
        if source.startswith("//", i):
            while i < n and source[i] != "\n":
                i += 1
            continue
        if source.startswith("/*", i):
            end = source.find("*/", i + 2)
            if end < 0:
                err("unterminated comment")
            line += source.count("\n", i, end)
            i = end + 2
            continue
        start_line = line
        if c.isalpha() or c in "_$":
            j = i
            while j < n and (source[j].isalnum() or source[j] in "_$"):
                j += 1
            word = source[i:j]
            kind = "kw" if word in KEYWORDS else "id"
            toks.append(Tok(kind, word, start_line))
            i = j
        elif c.isdigit() or (c == "." and i + 1 < n
                             and source[i + 1].isdigit()):
            j = i
            is_float = False
            if source.startswith(("0x", "0X"), i):
                j = i + 2
                while j < n and (source[j] in "0123456789abcdefABCDEF_"):
                    j += 1
                raw = source[i:j].replace("_", "")
                if len(raw) <= 2:
                    err("hex literal with no digits", start_line)
                toks.append(Tok("num", int(raw, 16), start_line, False))
                i = j
            elif source.startswith(("0b", "0B", "0o", "0O"), i):
                base = 2 if source[i + 1] in "bB" else 8
                digits = "01" if base == 2 else "01234567"
                j = i + 2
                while j < n and (source[j].isdigit() or source[j] == "_"):
                    j += 1
                raw = source[i + 2:j].replace("_", "")
                if not raw or any(d not in digits for d in raw):
                    err("invalid %s literal"
                        % ("binary" if base == 2 else "octal"),
                        start_line)
                toks.append(Tok("num", int(raw, base), start_line, False))
                i = j
            else:
                while j < n and (source[j].isdigit() or source[j] == "_"):
                    j += 1
                if j < n and source[j] == ".":
                    is_float = True
                    j += 1
                    while j < n and (source[j].isdigit()
                                     or source[j] == "_"):
                        j += 1
                if j < n and source[j] in "eE":
                    k = j + 1
                    if k < n and source[k] in "+-":
                        k += 1
                    if k < n and source[k].isdigit():
                        is_float = True
                        j = k
                        while j < n and source[j].isdigit():
                            j += 1
                raw = source[i:j].replace("_", "")
                if len(raw) > 1 and raw[0] == "0" and \
                        raw[1].isdigit():
                    err("legacy octal / leading-zero numbers are "
                        "not converted", start_line)
                if j < n and source[j] == "n":
                    err("BigInt literals are not converted", start_line)
                if not is_float and len(raw) > 16:
                    # 17+ digits always exceeds 2^53-1; refuse
                    # here so a huge literal (past Python's int
                    # digit limit) reports int-range instead of
                    # raising ValueError out of the tokenizer.
                    raise RefuseDiag(
                        start_line, "int-range",
                        "integer literal beyond 2^53-1 is already "
                        "rounded in JS; write it as a float")
                val = float(raw) if is_float else int(raw)
                toks.append(Tok("num", val, start_line, is_float))
                i = j
        elif c in "\"'":
            quote = c
            i += 1
            out = []
            while i < n and source[i] != quote:
                ch = source[i]
                if ch == "\n":
                    err("unterminated string", start_line)
                if ch == "\\":
                    i += 1
                    if i >= n:
                        break
                    text, i = _decode_escape(source, i, start_line)
                    out.append(text)
                else:
                    out.append(ch)
                    i += 1
            if i >= n:
                err("unterminated string", start_line)
            i += 1
            toks.append(Tok("str", _combine_surrogates(
                "".join(out), start_line), start_line))
        elif c == "`":
            i += 1
            parts = []
            buf = []
            while i < n and source[i] != "`":
                if source.startswith("${", i):
                    if buf:
                        parts.append(("str", "".join(buf)))
                        buf = []
                    depth = 1
                    j = i + 2
                    while j < n and depth:
                        if source[j] == "{":
                            depth += 1
                        elif source[j] == "}":
                            depth -= 1
                            if depth == 0:
                                break
                        elif source[j] in "\"'`":
                            q = source[j]
                            j += 1
                            while j < n and source[j] != q:
                                if source[j] == "\\":
                                    j += 1
                                j += 1
                        j += 1
                    if depth:
                        err("unterminated template literal", start_line)
                    inner = source[i + 2:j]
                    parts.append(("expr", tokenize(inner, line)))
                    line += inner.count("\n")
                    i = j + 1
                elif source[i] == "\\" and i + 1 < n:
                    text, i = _decode_escape(source, i + 1,
                                             start_line)
                    buf.append(text)
                else:
                    if source[i] == "\r":
                        if i + 1 < n and source[i + 1] == "\n":
                            i += 1
                        line += 1
                        buf.append("\n")
                    else:
                        if source[i] == "\n":
                            line += 1
                        buf.append(source[i])
                    i += 1
            if i >= n:
                err("unterminated template literal", start_line)
            i += 1
            if buf or not parts:
                parts.append(("str", "".join(buf)))
            parts = [(k, _combine_surrogates(v, start_line)
                      if k == "str" else v) for k, v in parts]
            toks.append(Tok("tpl", None, start_line, parts))
        elif c == "/" and not _can_end_expr(prev):
            # regex literal
            j = i + 1
            in_class = False
            while j < n and source[j] != "\n":
                if source[j] == "\\":
                    j += 1
                elif source[j] == "[":
                    in_class = True
                elif source[j] == "]":
                    in_class = False
                elif source[j] == "/" and not in_class:
                    break
                j += 1
            j += 1
            while j < n and source[j].isalpha():
                j += 1
            toks.append(Tok("regex", source[i:j], start_line))
            i = j
        else:
            for op in OPERATORS:
                if source.startswith(op, i):
                    toks.append(Tok("op", op, start_line))
                    i += len(op)
                    break
            else:
                err("unexpected character %r" % c, start_line)
        prev = toks[-1]
    toks.append(Tok("eof", None, line))
    return toks


def _can_end_expr(tok):
    if tok is None:
        return False
    if tok.kind in ("num", "str", "tpl", "regex", "id"):
        return True
    if tok.kind == "kw":
        return tok.value in ("true", "false", "null", "undefined",
                             "this")
    return tok.value in (")", "]", "}", "++", "--")


class RefuseDiag(Exception):
    def __init__(self, line, code, message):
        self.diag = Diag(line, code, message)


def node(kind, line, **kw):
    d = {"kind": kind, "line": line}
    d.update(kw)
    return d


class Parser:
    def __init__(self, toks):
        self.toks = toks
        self.i = 0

    def peek(self, k=0):
        return self.toks[min(self.i + k, len(self.toks) - 1)]

    def next(self):
        t = self.toks[self.i]
        if t.kind != "eof":
            self.i += 1
        return t

    def at_op(self, *ops):
        t = self.peek()
        return t.kind == "op" and t.value in ops

    def at_kw(self, *kws):
        t = self.peek()
        return t.kind == "kw" and t.value in kws

    def expect_op(self, op):
        t = self.next()
        if t.kind != "op" or t.value != op:
            self.fail(t, "syntax", "expected %r, got %r" % (op, t.value))
        return t

    def fail(self, tok, code, message):
        raise RefuseDiag(tok.line, code, message)

    def semi(self):
        # Semicolons are required in the supported subset; ASI is
        # refused rather than guessed (a missing semicolon before
        # ( or [ would silently change meaning).
        if self.at_op(";"):
            self.next()
        elif self.at_op("}") or self.peek().kind == "eof":
            pass
        else:
            self.fail(self.peek(), "syntax",
                      "expected ';' (automatic semicolon insertion "
                      "is not converted; add explicit semicolons)")

    def semi_or_newline(self, line):
        # return/break/continue: a line terminator right after the
        # keyword ends the statement in JS (restricted production),
        # so the next line is a separate statement.
        if self.at_op(";"):
            self.next()
        elif self.at_op("}") or self.peek().kind == "eof" or \
                self.peek().line > line:
            pass
        else:
            self.semi()

    def accept_name(self, what):
        t = self.peek()
        if t.kind == "id" and t.value in ("enum", "debugger"):
            self.fail(t, "syntax",
                      "%r is a reserved word in JS" % (t.value,))
        if t.kind == "id" or (t.kind == "kw"
                              and t.value in IDENT_KWS):
            return self.next()
        self.fail(t, "syntax", "expected %s" % what)

    # ---------- statements ----------
    def program(self):
        body = []
        while self.peek().kind != "eof":
            body.append(self.statement(top=True))
        return body

    def block(self):
        t = self.expect_op("{")
        body = []
        while not self.at_op("}"):
            if self.peek().kind == "eof":
                self.fail(t, "syntax", "unterminated block")
            body.append(self.statement())
        self.next()
        return node("block", t.line, body=body)

    def statement(self, top=False, single=False):
        t = self.peek()
        if single and self.at_kw("let", "const"):
            self.fail(t, "syntax",
                      "a let/const declaration cannot be the bare "
                      "body of if/while/for in JS; wrap it in { }")
        if t.kind == "kw" and t.value in REFUSED_KEYWORDS and \
                not (t.value in IDENT_KWS
                     and self.peek(1).kind == "op"
                     and self.peek(1).value in (";", "=", "(", ".",
                                                "[", "++", "--")):
            self.fail(t, "unsupported", REFUSED_KEYWORDS[t.value])
        if self.at_op("{"):
            return self.block()
        if self.at_op(";"):
            self.next()
            return node("empty", t.line)
        if self.at_kw("function"):
            if not top:
                self.fail(t, "unsupported",
                          "nested functions/closures are not "
                          "converted; lift to top level")
            return self.function_decl()
        if self.at_kw("let", "const"):
            decl = self.var_decl()
            self.semi()
            return decl
        if self.at_kw("if"):
            self.next()
            self.expect_op("(")
            cond = self.expr()
            self.expect_op(")")
            then = self.statement(single=True)
            otherwise = None
            if self.at_kw("else"):
                self.next()
                otherwise = self.statement(single=True)
            return node("if", t.line, cond=cond, then=then,
                        otherwise=otherwise)
        if self.at_kw("while"):
            self.next()
            self.expect_op("(")
            cond = self.expr()
            self.expect_op(")")
            return node("while", t.line, cond=cond,
                        body=self.statement(single=True))
        if self.at_kw("do"):
            self.next()
            body = self.statement(single=True)
            if not self.at_kw("while"):
                self.fail(self.peek(), "syntax", "expected while")
            self.next()
            self.expect_op("(")
            cond = self.expr()
            self.expect_op(")")
            self.semi()
            return node("dowhile", t.line, cond=cond, body=body)
        if self.at_kw("for"):
            return self.for_stmt()
        if self.at_kw("return"):
            self.next()
            if self.at_op(";") or self.at_op("}") or \
                    self.peek().kind == "eof" or \
                    self.peek().line > t.line:
                # Restricted production: `return` then a newline
                # returns undefined; the next line is a new
                # statement, not the returned value.
                self.semi_or_newline(t.line)
                return node("return", t.line, value=None)
            value = self.expr()
            self.semi()
            return node("return", t.line, value=value)
        if self.at_kw("break", "continue"):
            self.next()
            if self.peek().kind == "id" and \
                    self.peek().line == t.line:
                self.fail(t, "unsupported", "labels are not converted")
            self.semi_or_newline(t.line)
            return node(t.value, t.line)
        # expression statement
        e = self.expr()
        self.semi()
        return node("exprstmt", t.line, value=e)

    def var_decl(self, allow_no_init=False):
        t = self.next()  # let/const
        decls = []
        while True:
            name_tok = self.peek()
            if name_tok.kind == "op" and name_tok.value in ("{", "["):
                self.fail(name_tok, "unsupported",
                          "destructuring is not converted")
            name_tok = self.accept_name("a variable name")
            init = None
            if self.at_op("="):
                self.next()
                init = self.expr()
            elif t.value == "const" and not allow_no_init:
                self.fail(name_tok, "syntax",
                          "const needs an initializer")
            decls.append((name_tok.value, init, name_tok.line))
            if self.at_op(","):
                self.next()
                continue
            break
        return node("decl", t.line, const=(t.value == "const"),
                    decls=decls)

    def function_decl(self):
        t = self.next()  # function
        if self.at_op("*"):
            self.fail(t, "unsupported", "generators are not converted")
        name_tok = self.accept_name("a function name")
        self.expect_op("(")
        params = []
        if not self.at_op(")"):
            while True:
                if self.at_op("..."):
                    self.fail(self.peek(), "unsupported",
                              "rest parameters are not converted")
                p = self.peek()
                if p.kind == "op" and p.value in ("{", "["):
                    self.fail(p, "unsupported",
                              "destructured parameters are not "
                              "converted")
                p = self.accept_name("a parameter name")
                if self.at_op("="):
                    self.fail(p, "unsupported",
                              "default parameter values are not "
                              "converted; pass explicitly")
                params.append(p.value)
                if self.at_op(","):
                    self.next()
                    if self.at_op(")"):
                        break
                    continue
                break
        self.expect_op(")")
        body = self.block()
        return node("func", t.line, name=name_tok.value,
                    params=params, body=body["body"])

    def for_stmt(self):
        t = self.next()  # for
        self.expect_op("(")
        init = None
        if self.at_kw("let", "const"):
            init = self.var_decl(allow_no_init=True)
        elif not self.at_op(";"):
            init = node("exprstmt", self.peek().line, value=self.expr())
        # for-of / for-in
        if self.at_kw("of", "in"):
            kw = self.next()
            if kw.value == "in":
                self.fail(kw, "unsupported",
                          "for-in is not converted; use for-of over "
                          "an array or an index loop")
            if init is None or init["kind"] != "decl" or \
                    len(init["decls"]) != 1 or \
                    init["decls"][0][1] is not None:
                self.fail(t, "unsupported",
                          "for-of needs a single let/const name")
            iterable = self.expr()
            self.expect_op(")")
            return node("forof", t.line, name=init["decls"][0][0],
                        const=init["const"], iterable=iterable,
                        body=self.statement(single=True))
        self.expect_op(";")
        cond = None if self.at_op(";") else self.expr()
        self.expect_op(";")
        update = None if self.at_op(")") else self.expr()
        self.expect_op(")")
        return node("for", t.line, init=init, cond=cond,
                    update=update, body=self.statement(single=True))

    def _always_returns(self, stmts):
        if not stmts:
            return False
        last = stmts[-1]
        if last["kind"] == "return":
            return last["value"] is not None
        if last["kind"] == "block":
            return self._always_returns(last["body"])
        if last["kind"] == "if" and last["otherwise"] is not None:
            return self._always_returns([last["then"]]) and \
                self._always_returns([last["otherwise"]])
        return False

    # ---------- expressions ----------
    def expr(self):
        return self.assign_expr()

    def assign_expr(self):
        left = self.ternary()
        t = self.peek()
        if t.kind == "op" and t.value in (
                "=", "+=", "-=", "*=", "/=", "%=", "**=", "&=", "|=",
                "^="):
            self.next()
            if t.value in ("&=", "|=", "^=", "**="):
                self.fail(t, "unsupported",
                          "operator %s is not converted" % (t.value,))
            value = self.assign_expr()
            return node("assign", t.line, op=t.value, target=left,
                        value=value)
        return left

    def ternary(self):
        cond = self.binary(1)
        if self.at_op("?"):
            t = self.next()
            self.fail(t, "unsupported",
                      "the ternary operator is not converted; "
                      "rewrite as if/else")
        if self.at_op("??"):
            self.fail(self.peek(), "unsupported",
                      "?? is not converted; null/undefined are "
                      "unsupported")
        return cond

    PRECEDENCE = [
        ("||",), ("&&",), ("==", "!=", "===", "!=="),
        ("<", "<=", ">", ">="), ("<<", ">>"), ("+", "-"),
        ("*", "/", "%"), ("**",),
    ]

    def binary(self, level):
        if level > len(self.PRECEDENCE):
            return self.unary()
        left = self.binary(level + 1)
        while True:
            t = self.peek()
            if t.kind == "kw" and t.value in ("in", "instanceof"):
                self.fail(t, "unsupported",
                          "the %s operator is not converted" % (t.value,))
            if t.kind != "op" or t.value not in \
                    self.PRECEDENCE[level - 1]:
                return left
            self.next()
            if t.value in ("<<", ">>"):
                self.fail(t, "unsupported",
                          "bitwise shifts are not converted (JS "
                          "shifts are 32-bit; Ache ints are 64-bit)")
            if t.value == "**":
                # ** is right-associative in JS: 2**3**2 is
                # 2**(3**2) = 512, not (2**3)**2. A unary
                # expression on the left (-2**2) is a SyntaxError.
                if left["kind"] == "unary" and \
                        not left.get("paren"):
                    self.fail(t, "syntax",
                              "a unary expression cannot be the "
                              "left operand of ** in JS; "
                              "parenthesize it")
                right = self.binary(level)
                return node("binop", t.line, op=t.value, left=left,
                            right=right)
            right = self.binary(level + 1)
            left = node("binop", t.line, op=t.value, left=left,
                        right=right)

    def unary(self):
        t = self.peek()
        if t.kind == "kw" and t.value in REFUSED_KEYWORDS and \
                t.value not in IDENT_KWS:
            self.fail(t, "unsupported", REFUSED_KEYWORDS[t.value])
        if t.kind == "op" and t.value in ("!", "-", "+", "~",
                                          "++", "--"):
            self.next()
            if t.value == "~":
                self.fail(t, "unsupported",
                          "bitwise not is not converted (32-bit JS "
                          "semantics)")
            operand = self.unary()
            if t.value in ("++", "--"):
                return node("preinc", t.line, op=t.value,
                            target=operand)
            return node("unary", t.line, op=t.value, operand=operand)
        e = self.postfix()
        t = self.peek()
        if t.kind == "op" and t.value in ("++", "--") and \
                t.line == self.toks[self.i - 1].line:
            # Postfix ++/-- cannot cross a line terminator in JS.
            self.next()
            return node("postinc", t.line, op=t.value, target=e)
        return e

    def postfix(self):
        e = self.primary()
        while True:
            t = self.peek()
            if self.at_op("."):
                self.next()
                name = self.peek()
                if name.kind not in ("id", "kw"):
                    self.fail(name, "syntax",
                              "expected a property name")
                self.next()
                e = node("member", t.line, obj=e, name=name.value)
            elif self.at_op("?."):
                self.fail(t, "unsupported",
                          "optional chaining is not converted")
            elif self.at_op("["):
                self.next()
                index = self.expr()
                self.expect_op("]")
                e = node("index", t.line, obj=e, index=index)
            elif self.at_op("("):
                self.next()
                args = []
                if not self.at_op(")"):
                    while True:
                        if self.at_op("..."):
                            self.fail(self.peek(), "unsupported",
                                      "spread arguments are not "
                                      "converted")
                        args.append(self.expr())
                        if self.at_op(","):
                            self.next()
                            if self.at_op(")"):
                                break
                            continue
                        break
                self.expect_op(")")
                e = node("call", t.line, func=e, args=args)
            else:
                return e

    def primary(self):
        t = self.next()
        if t.kind == "num":
            return node("num", t.line, value=t.value,
                        is_float=t.extra)
        if t.kind == "str":
            return node("str", t.line, value=t.value)
        if t.kind == "tpl":
            parts = []
            for kind, val in t.extra:
                if kind == "str":
                    parts.append(("str", val))
                else:
                    sub = Parser(val)
                    parts.append(("expr", sub.expr()))
                    if sub.peek().kind != "eof":
                        self.fail(t, "syntax",
                                  "bad template interpolation")
            return node("tpl", t.line, parts=parts)
        if t.kind == "regex":
            self.fail(t, "unsupported",
                      "regular expressions are not converted")
        if t.kind == "kw":
            if t.value in ("true", "false"):
                return node("bool", t.line, value=(t.value == "true"))
            if t.value in ("null", "undefined"):
                self.fail(t, "unsupported",
                          "%s is not converted; Ache has no null"
                          % (t.value,))
            if t.value == "function":
                self.fail(t, "unsupported",
                          "function expressions/closures are not "
                          "converted; use a top-level declaration")
            if t.value in IDENT_KWS:
                return node("name", t.line, name=t.value)
            self.fail(t, "syntax", "unexpected %r" % (t.value,))
        if t.kind == "id":
            if t.value in ("enum", "debugger"):
                self.fail(t, "syntax",
                          "%r is a reserved word in JS" % (t.value,))
            if self.at_op("=>"):
                self.fail(t, "unsupported",
                          "arrow functions/closures are not "
                          "converted; use a top-level declaration")
            return node("name", t.line, name=t.value)
        if t.kind == "op":
            if t.value == "(":
                # arrow parameter list?
                save = self.i
                depth = 1
                j = self.i
                while j < len(self.toks) and depth:
                    tk = self.toks[j]
                    if tk.kind == "op" and tk.value == "(":
                        depth += 1
                    elif tk.kind == "op" and tk.value == ")":
                        depth -= 1
                    j += 1
                if j < len(self.toks) and \
                        self.toks[j].kind == "op" and \
                        self.toks[j].value == "=>":
                    self.fail(t, "unsupported",
                              "arrow functions/closures are not "
                              "converted; use a top-level declaration")
                self.i = save
                e = self.expr()
                self.expect_op(")")
                if isinstance(e, dict):
                    e = dict(e, paren=True)
                return e
            if t.value == "[":
                elts = []
                if not self.at_op("]"):
                    while True:
                        if self.at_op(",") or self.at_op("..."):
                            self.fail(self.peek(), "unsupported",
                                      "sparse/spread arrays are not "
                                      "converted")
                        elts.append(self.expr())
                        if self.at_op(","):
                            self.next()
                            if self.at_op("]"):
                                break
                            continue
                        break
                self.expect_op("]")
                return node("array", t.line, elts=elts)
            if t.value == "{":
                self.fail(t, "unsupported",
                          "object literals are not converted; Ache "
                          "structs come from classes, which JS "
                          "conversion does not support yet")
        self.fail(t, "syntax", "unexpected token %r" % (t.value,))


def walk(n):
    if isinstance(n, dict):
        yield n
        for v in n.values():
            yield from walk(v)
    elif isinstance(n, (list, tuple)):
        for v in n:
            yield from walk(v)


HELPER_FN_NAMES = {
    "js_num_str", "js_console_str", "js_bool_str", "js_bool_int",
    "js_trunc", "js_round", "js_sign", "js_index_of_from",
    "js_replace_all", "js_char_at", "js_char_code_at", "js_slice",
    "js_substring", "js_replace_first", "js_parse_int",
    "js_parse_float", "js_is_integer", "js_min_float",
    "js_max_float", "js_repeat", "js_iadd", "js_isub", "js_imul",
    "js_pow_int", "js_pow_float", "js_utf16_units",
    "js_utf16_cmp",
}
JS_BUILTIN_GLOBALS = {
    "Math", "console", "Number", "Object", "Array", "JSON",
    "Reflect", "Promise", "parseInt", "parseFloat", "String",
    "Boolean", "isNaN", "isFinite", "require", "eval", "Symbol",
    "BigInt", "Date", "RegExp", "Map", "Set", "WeakMap", "WeakSet",
    "Proxy",
}


def _valid_ache_name(name):
    if not name or not (name[0].isalpha() and name[0].isascii()
                        or name[0] == "_"):
        return False
    return all(c.isascii() and (c.isalnum() or c == "_")
               for c in name)


def _is_pure(n):
    """No calls, assignments or ++/-- anywhere inside."""
    for x in walk(n):
        if x["kind"] in ("call", "assign", "preinc", "postinc"):
            return False
    return True


class JsConverter:
    def __init__(self, source, name="library"):
        self.source = source
        self.name = name
        self.diags = []
        self.helpers = set()
        self.functions = {}   # name -> (param types, return type)
        self.func_nodes = {}
        self.globals = {}     # name -> type
        self._global_clears = []
        self._global_fixups = []
        self.global_consts = set()
        self._loop_depth = 0
        self._in_function = False
        self._split_ok = False

    def diag(self, n, code, message):
        line = n.get("line", 0) if isinstance(n, dict) else 0
        self.diags.append(Diag(line, code, message))
        raise Refuse(message)

    # ---------- scope resolution / alpha-renaming ----------
    def rename_scopes(self, body):
        """Resolve every binding lexically. Ache has no bare
        blocks and the converter flattens them, so a JS binding
        that shadows an enclosing one (or is not a valid Ache
        name, or collides with a helper/builtin) is renamed to a
        fresh __vN; references are rewritten to match. Duplicate
        declarations in one scope and temporal-dead-zone uses are
        refused here, matching JS SyntaxError/ReferenceError."""
        all_names = set()
        for n in walk(body):
            if n["kind"] == "name":
                all_names.add(n["name"])
            elif n["kind"] == "decl":
                all_names.update(d[0] for d in n["decls"])
            elif n["kind"] == "func":
                all_names.add(n["name"])
                all_names.update(n["params"])
            elif n["kind"] == "forof":
                all_names.add(n["name"])
        counter = [0]

        def fresh():
            while True:
                counter[0] += 1
                cand = "__v%d" % counter[0]
                if cand not in all_names:
                    all_names.add(cand)
                    return cand

        def ache_name(orig, scopes):
            taken = {v for sc in scopes for v in sc.values() if v}
            if _valid_ache_name(orig) and orig not in RESERVED \
                    and orig not in HELPER_FN_NAMES \
                    and orig not in taken:
                return orig
            return fresh()

        # Top scope: functions and globals, pre-registered so
        # function bodies can reference later globals (the TDZ
        # call-order check happens in _run).
        top = {}
        for s in body:
            names = []
            if s["kind"] == "func":
                names = [(s["name"], s["line"])]
            elif s["kind"] == "decl":
                names = [(d[0], d[2]) for d in s["decls"]]
            for nm, line in names:
                if nm in top:
                    self.diag({"line": line}, "syntax",
                              "duplicate declaration of %r "
                              "(SyntaxError in JS)" % nm)
                top[nm] = ache_name(nm, [top])
        for s in body:
            if s["kind"] == "func":
                s["name"] = top[s["name"]] \
                    if s["name"] in top else s["name"]
        # The loop above renamed func nodes; decl tuples and
        # references still carry original names and are rewritten
        # by the walkers below using `top` keyed by original.
        # (Func names were the only pre-renamed nodes; recover the
        # original->ache map before walking.)
        self._top_orig = dict(top)

        def lookup(name, scopes, node):
            for sc in reversed(scopes):
                if name in sc:
                    if sc[name] is None:
                        self.diag(node, "unsupported",
                                  "%r is used before its "
                                  "declaration (temporal dead zone)"
                                  % name)
                    return sc[name]
            return None

        def walk_expr(n, scopes):
            if isinstance(n, dict):
                if n.get("kind") == "name":
                    ache = lookup(n["name"], scopes, n)
                    if ache is not None:
                        n["name"] = ache
                    return
                for v in n.values():
                    walk_expr(v, scopes)
            elif isinstance(n, (list, tuple)):
                for v in n:
                    walk_expr(v, scopes)

        def walk_stmts(stmts, scopes, top_level=False):
            if not top_level:
                scope = scopes[-1]
                for s in stmts:
                    if s["kind"] == "decl":
                        for nm, _init, line in s["decls"]:
                            if nm in scope:
                                self.diag(
                                    {"line": line}, "syntax",
                                    "duplicate declaration of %r "
                                    "(SyntaxError in JS)" % nm)
                            scope[nm] = None  # TDZ until declared
            for s in stmts:
                walk_stmt(s, scopes, top_level)

        def walk_stmt(s, scopes, top_level=False):
            k = s["kind"]
            if k == "decl":
                new_decls = []
                for nm, init, line in s["decls"]:
                    if init is not None:
                        walk_expr(init, scopes)
                    if top_level:
                        ache = top[nm]
                    else:
                        ache = ache_name(nm, scopes)
                        scopes[-1][nm] = ache
                    new_decls.append((ache, init, line))
                s["decls"] = new_decls
            elif k == "func":
                scope = {}
                params = []
                for p in s["params"]:
                    if p in scope:
                        self.diag(s, "syntax",
                                  "duplicate parameter %r "
                                  "(SyntaxError in JS)" % p)
                    ache = ache_name(p, scopes + [scope])
                    scope[p] = ache
                    params.append(ache)
                s["params"] = params
                walk_stmts(s["body"], scopes + [scope])
            elif k == "block":
                walk_stmts(s["body"], scopes + [{}])
            elif k == "if":
                walk_expr(s["cond"], scopes)
                walk_stmt(s["then"], scopes)
                if s["otherwise"] is not None:
                    walk_stmt(s["otherwise"], scopes)
            elif k in ("while", "dowhile"):
                walk_expr(s["cond"], scopes)
                walk_stmt(s["body"], scopes)
            elif k == "for":
                init = s["init"]
                if init is not None and init["kind"] == "decl":
                    scope = {}
                    for nm, _i, line in init["decls"]:
                        if nm in scope:
                            self.diag({"line": line}, "syntax",
                                      "duplicate declaration of %r"
                                      % nm)
                        scope[nm] = None
                    inner = scopes + [scope]
                    walk_stmt(init, inner)
                    if s["cond"] is not None:
                        walk_expr(s["cond"], inner)
                    if s["update"] is not None:
                        walk_expr(s["update"], inner)
                    walk_stmt(s["body"], inner)
                else:
                    if init is not None:
                        walk_stmt(init, scopes)
                    if s["cond"] is not None:
                        walk_expr(s["cond"], scopes)
                    if s["update"] is not None:
                        walk_expr(s["update"], scopes)
                    walk_stmt(s["body"], scopes)
            elif k == "forof":
                walk_expr(s["iterable"], scopes)
                scope = {s["name"]: ache_name(s["name"], scopes)}
                s["name"] = scope[s["name"]] \
                    if False else list(scope.values())[0]
                walk_stmt(s["body"], scopes + [scope])
            elif k == "return":
                if s["value"] is not None:
                    walk_expr(s["value"], scopes)
            elif k == "exprstmt":
                walk_expr(s["value"], scopes)
            # break/continue/empty: nothing

        walk_stmts(body, [top], top_level=True)

    @staticmethod
    def _neg_literal(n):
        return n["kind"] == "unary" and n["op"] == "-" and \
            n["operand"]["kind"] == "num" and \
            n["operand"]["value"] > 0 and \
            not n["operand"]["is_float"]

    def shadowed(self, name, env):
        """True if a user binding hides the JS builtin `name`."""
        return name in env or name in self.globals or \
            name in self.functions or name in self.func_nodes

    # ---------- type hints ----------
    def type_hint(self, n, env):
        k = n["kind"]
        if k == "num":
            return "float" if n["is_float"] else "int"
        if k == "str" or k == "tpl":
            return "string"
        if k == "bool":
            return "bool"
        if k == "name":
            if n["name"] in env:
                return env[n["name"]]
            return self.globals.get(n["name"])
        if k == "array":
            if not n["elts"]:
                return "list-unknown"
            ets = {self.type_hint(e, env) for e in n["elts"]}
            if len(ets) == 1:
                return "list-" + ets.pop()
            if ets == {"int", "float"}:
                return "list-float"
            return "list-mixed"
        if k == "binop":
            op = n["op"]
            if op in ("===", "!==", "<", "<=", ">", ">="):
                return "bool"
            if op in ("&&", "||"):
                return "bool"
            lt = self.type_hint(n["left"], env)
            rt = self.type_hint(n["right"], env)
            if op == "+" and (lt == "string" or rt == "string"):
                return "string"
            if op == "/":
                return "float"
            if lt == "float" or rt == "float":
                return "float"
            if lt == "int" and rt == "int":
                if op == "*" and (
                        self._neg_literal(n["left"])
                        or self._neg_literal(n["right"])):
                    return "float"  # 0 * -1 is -0 in JS
                return "int"
            return None
        if k == "unary":
            if n["op"] == "!":
                return "bool"
            ot = self.type_hint(n["operand"], env)
            if n["op"] == "-" and ot == "int":
                # JS -0 is a float value Ache int cannot hold:
                # negating a non-literal int yields float so the
                # sign of zero survives. A nonzero literal stays
                # int (slice(1, -1), -7 % 2).
                if n["operand"]["kind"] == "num" and \
                        n["operand"]["value"] != 0:
                    return "int"
                return "float"
            return ot
        if k == "index":
            ot = self.type_hint(n["obj"], env)
            if ot == "string":
                return "string"
            if ot and ot.startswith("list-"):
                return ot[5:]
            return None
        if k == "member":
            if n["name"] == "length":
                return "int"
            if n["obj"]["kind"] == "name" and \
                    n["obj"]["name"] == "Math" and \
                    not self.shadowed("Math", env) and \
                    n["name"] in ("PI", "E"):
                return "float"
            return None
        if k == "call":
            f = n["func"]
            if f["kind"] == "name":
                if f["name"] in self.functions:
                    ret = self.functions[f["name"]][1]
                    return ret if ret else "void"
                if f["name"] in env or f["name"] in self.globals:
                    return None
                if f["name"] in ("parseInt",):
                    return "int"
                if f["name"] in ("parseFloat", "Number"):
                    return "float"
                if f["name"] == "String":
                    return "string"
                if f["name"] == "Boolean":
                    return "bool"
            if f["kind"] == "member":
                obj, m = f["obj"], f["name"]
                if obj["kind"] == "name" and obj["name"] == "Math" \
                        and not self.shadowed("Math", env):
                    if m in ("floor", "ceil", "trunc", "round",
                             "sqrt", "sign"):
                        return "float"
                    if m in ("abs", "min", "max", "pow"):
                        ats = [self.type_hint(a, env)
                               for a in n["args"]]
                        if ats and all(a == "int" for a in ats):
                            return "int"
                        return "float"
                    return None
                if obj["kind"] == "name" and obj["name"] == "Number" \
                        and not self.shadowed("Number", env):
                    if m in ("isNaN", "isFinite", "isInteger"):
                        return "bool"
                    return None
                if obj["kind"] == "name" and \
                        obj["name"] == "console" and \
                        not self.shadowed("console", env):
                    return "void"
                ot = self.type_hint(obj, env)
                if ot == "string":
                    if m == "charCodeAt":
                        return "float"  # NaN when out of bounds
                    if m in ("indexOf", "lastIndexOf"):
                        return "int"
                    if m in ("includes", "startsWith", "endsWith"):
                        return "bool"
                    if m == "split":
                        return "list-string"
                    return "string"
                if ot and ot.startswith("list-"):
                    if m in ("push", "sort", "reverse"):
                        return "void"
                    if m == "pop":
                        return ot[5:]
                    if m == "join":
                        return "string"
                    if m in ("includes", "indexOf"):
                        return "bool" if m == "includes" else "int"
            return None
        if k in ("preinc", "postinc"):
            return self.type_hint(n["target"], env)
        return None

    # ---------- inference ----------
    def infer_params(self, fn, call_evidence):
        env = {}
        ptypes = []
        for idx, pname in enumerate(fn["params"]):
            evidence = set(call_evidence.get((fn["name"], idx), ()))
            weak = set()
            for n in walk(fn["body"]):
                if n["kind"] == "binop":
                    for side, other in ((n["left"], n["right"]),
                                        (n["right"], n["left"])):
                        if side["kind"] == "name" and \
                                side["name"] == pname:
                            ot = self.type_hint(other, {})
                            if ot in ("string", "bool"):
                                evidence.add(ot)
                            elif ot in ("int", "float"):
                                # x * 2 does not prove x is an int:
                                # JS callers may pass 1.5.
                                weak.add(ot)
                            if n["op"] == "%":
                                evidence.add("int")
                            if n["op"] == "/" and side is n["left"]:
                                evidence.add("float")
                if n["kind"] == "index" and \
                        n["index"]["kind"] == "name" and \
                        n["index"]["name"] == pname:
                    evidence.add("int")
                if n["kind"] == "member" and \
                        n["obj"]["kind"] == "name" and \
                        n["obj"]["name"] == pname:
                    if n["name"] in ("push", "pop", "sort",
                                     "reverse", "includes",
                                     "indexOf", "slice", "concat"):
                        evidence.add("list-unknown")
                    elif n["name"] == "join":
                        evidence.add("list-string")
                    elif n["name"] in STRING_METHODS:
                        evidence.add("string")
                if n["kind"] == "call" and \
                        n["func"]["kind"] == "member" and \
                        n["func"]["obj"]["kind"] == "name" and \
                        n["func"]["obj"]["name"] == "Math" and \
                        n["args"] and n["args"][0]["kind"] == "name" \
                        and n["args"][0]["name"] == pname:
                    evidence.add("float")
            evidence.discard("bool")
            if not evidence and len(weak) == 1 and \
                    weak != {"int"}:
                evidence = weak
            elif not evidence and weak == {"int", "float"}:
                evidence = {"float"}
            lists = {e for e in evidence if e.startswith("list-")}
            if lists:
                evidence -= lists
                lists.discard("list-unknown")
                if evidence or len(lists) > 1:
                    self.diag(fn, "ambiguous-type",
                              "conflicting type evidence for "
                              "parameter %r of %s" % (pname, fn["name"]))
                if not lists:
                    self.diag(fn, "ambiguous-type",
                              "cannot infer element type of array "
                              "parameter %r of %s; call it with "
                              "[1] or [\"a\"] in this file"
                              % (pname, fn["name"]))
                t = lists.pop()
                if t not in ("list-int", "list-string"):
                    self.diag(fn, "unsupported",
                              "%s array parameters are not "
                              "converted (int/string only)" % t)
                env[pname] = t
                ptypes.append(t)
                continue
            if len(evidence) == 1:
                t = evidence.pop()
            elif evidence == {"int", "float"}:
                t = "float"
            elif not evidence:
                self.diag(fn, "ambiguous-type",
                          "cannot infer type of parameter %r of %s; "
                          "JS numbers need int or float evidence "
                          "(compare or compute against a literal, or "
                          "call it with one)" % (pname, fn["name"]))
            else:
                self.diag(fn, "ambiguous-type",
                          "conflicting type evidence %s for "
                          "parameter %r of %s"
                          % (sorted(evidence), pname, fn["name"]))
            env[pname] = t
            ptypes.append(t)
        return ptypes, env

    def infer_return(self, fn, env, final=False):
        env = dict(env)
        for n in walk(fn["body"]):
            if n["kind"] == "decl":
                for name, init, _line in n["decls"]:
                    if init is not None:
                        t = self.type_hint(init, env)
                        if t:
                            env[name] = t
            if n["kind"] == "forof":
                it = self.type_hint(n["iterable"], env)
                if it and it.startswith("list-"):
                    env[n["name"]] = it[5:]
                elif it == "string":
                    env[n["name"]] = "string"
        types = set()
        has_value = False
        has_bare = False

        def visit(stmts):
            nonlocal has_value, has_bare
            for s in stmts:
                if s["kind"] == "return":
                    if s["value"] is None:
                        has_bare = True
                    else:
                        has_value = True
                        t = self.type_hint(s["value"], env)
                        if t:
                            types.add(t)
                for key in ("body", "then", "otherwise"):
                    sub = s.get(key)
                    if isinstance(sub, dict):
                        visit([sub])
                    elif isinstance(sub, list):
                        visit(sub)
        visit(fn["body"])
        if not has_value:
            return None
        if has_bare:
            self.diag(fn, "ambiguous-type",
                      "%s returns a value on some paths and "
                      "undefined on others; return on every path"
                      % fn["name"])
        if any(t.startswith("list-") for t in types):
            self.diag(fn, "container-boundary",
                      "%s returns an array; arrays cannot cross an "
                      "Ache function boundary yet" % fn["name"])
        if not self._always_returns(fn["body"]):
            self.diag(fn, "missing-return",
                      "%s may finish without returning a value "
                      "(JS undefined); return on every path"
                      % fn["name"])
        if len(types) == 1 and "void" not in types:
            return types.pop()
        if types == {"int", "float"}:
            return "float"
        if not final and (not types or types == {"void"}):
            return None  # callee return type not inferred yet
        self.diag(fn, "ambiguous-type",
                  "cannot infer return type of %s (evidence: %s)"
                  % (fn["name"], sorted(types) or "none"))

    def _always_returns(self, stmts):
        if not stmts:
            return False
        last = stmts[-1]
        if last["kind"] == "return":
            return last["value"] is not None
        if last["kind"] == "block":
            return self._always_returns(last["body"])
        if last["kind"] == "if" and last["otherwise"] is not None:
            return self._always_returns([last["then"]]) and \
                self._always_returns([last["otherwise"]])
        return False

    # ---------- expressions ----------
    def expr(self, n, env, consts):
        k = n["kind"]
        m = getattr(self, "e_" + k, None)
        if m is None:
            self.diag(n, "unsupported", "unsupported expression %s" % k)
        return m(n, env, consts)

    def e_num(self, n, env, consts):
        v = n["value"]
        if n["is_float"]:
            r = repr(v)
            if "inf" in r or "nan" in r:
                self.diag(n, "float-literal",
                          "float literal %r not supported" % r)
            if "e" in r:
                mant, exp = r.split("e")
                if "." not in mant:
                    mant += ".0"
                return "%se%s" % (mant, exp)
            return r if "." in r else r + ".0"
        if abs(v) > 9007199254740991:
            self.diag(n, "int-range",
                      "integer literal beyond 2^53-1 is already "
                      "rounded in JS; write it as a float")
        return str(v)

    def e_str(self, n, env, consts):
        return ache_str_js(n["value"])

    def e_bool(self, n, env, consts):
        return "true" if n["value"] else "false"

    def e_name(self, n, env, consts):
        name = n["name"]
        if name in ("NaN", "Infinity"):
            self.diag(n, "unsupported",
                      "%s is not converted as a literal" % name)
        if name in RESERVED and name not in env and \
                name not in self.globals:
            self.diag(n, "reserved-name",
                      "name %r collides with an Ache builtin/keyword"
                      % name)
        if (name in self.functions or name in self.func_nodes) \
                and name not in env and name not in self.globals:
            self.diag(n, "unsupported",
                      "function %r used as a value is not "
                      "converted (closures are unsupported)" % name)
        if name not in env and name not in self.globals and \
                name not in self.functions:
            self.diag(n, "unknown-name",
                      "unknown name %r (undeclared variables and "
                      "globals from other files are not converted)"
                      % name)
        return name

    def require_int(self, n, env, what):
        if self.type_hint(n, env) != "int":
            self.diag(n, "ambiguous-type",
                      "%s must be provably an int (JS would "
                      "truncate/coerce a float or string)" % what)

    def require_string(self, n, env, what):
        if self.type_hint(n, env) != "string":
            self.diag(n, "ambiguous-type",
                      "%s must be provably a string (JS would "
                      "coerce)" % what)

    def ascii_guard(self, n, what):
        """Refuse byte-based string ops on a non-ASCII literal:
        JS counts UTF-16 code units, Ache counts bytes. (A
        variable receiver cannot be proven either way.)"""
        texts = []
        if n["kind"] == "str":
            texts = [n["value"]]
        elif n["kind"] == "tpl":
            texts = [v for k, v in n["parts"] if k == "str"]
        if any(ord(c) > 127 for t in texts for c in t):
            self.diag(n, "unsupported",
                      "%s on a non-ASCII string is not converted "
                      "(JS counts UTF-16 code units; Ache strings "
                      "are bytes)" % what)

    def _percent_free(self, n, env):
        """Provably contains no % (console format specifiers)."""
        k = n["kind"]
        if k == "str":
            return "%" not in n["value"]
        if k == "tpl":
            return all("%" not in v if kind == "str" else
                       self.type_hint(v, env) in ("int", "float",
                                                  "bool")
                       or self._percent_free(v, env)
                       for kind, v in n["parts"])
        if k == "binop" and n["op"] == "+":
            return all(self.type_hint(x, env) in
                       ("int", "float", "bool")
                       or self._percent_free(x, env)
                       for x in (n["left"], n["right"]))
        if k == "call" and n["func"]["kind"] == "member":
            f = n["func"]
            if f["name"] in ("replace", "replaceAll") and \
                    len(n["args"]) == 2:
                return self._percent_free(f["obj"], env) and \
                    n["args"][1]["kind"] == "str" and \
                    "%" not in n["args"][1]["value"]
            if f["name"] in ("trim", "toUpperCase", "toLowerCase",
                             "slice", "substring", "charAt",
                             "repeat", "concat"):
                return self._percent_free(f["obj"], env) and all(
                    self.type_hint(a, env) in ("int", "float",
                                               "bool")
                    or self._percent_free(a, env)
                    for a in n["args"])
            return False
        if k == "call" and n["func"]["kind"] == "name" and \
                n["func"]["name"] == "String" and n["args"]:
            return self.type_hint(n["args"][0], env) in \
                ("int", "float", "bool") or \
                self._percent_free(n["args"][0], env)
        return False

    def js_str_of(self, n, env, consts, console=False):
        """JS String(x) / template interpolation conversion.
        console=True is Node's util.inspect formatting, which
        prints -0 where String(-0) is "0"."""
        t = self.type_hint(n, env)
        e = self.expr(n, env, consts)
        if t == "string":
            return e
        if t == "int":
            return "str(%s)" % e
        if t == "float":
            self.helpers.add("num_str")
            if console:
                self.helpers.add("console_str")
                return "js_console_str(%s)" % e
            return "js_num_str(%s)" % e
        if t == "bool":
            self.helpers.add("bool_str")
            return "js_bool_str(%s)" % e
        self.diag(n, "ambiguous-type",
                  "cannot prove the type being converted to a "
                  "string; JS would coerce, Ache will not guess")

    def truthy(self, n, env, consts):
        t = self.type_hint(n, env)
        if t == "bool":
            return self.expr(n, env, consts)
        if n["kind"] not in ("name", "num", "str"):
            self.diag(n, "ambiguous-truthiness",
                      "condition is not provably boolean; compare "
                      "explicitly (x !== 0, s.length > 0, ...). "
                      "JS truthiness of computed values is not "
                      "converted")
        e = self.expr(n, env, consts)
        if t == "int":
            return "(%s != 0)" % e
        if t == "float":
            return "((%s != 0.0) && !is_nan(%s))" % (e, e)
        if t == "string":
            return "(len(%s) != 0)" % e
        if t and t.startswith("list-"):
            return "true"  # arrays are always truthy in JS
        self.diag(n, "ambiguous-truthiness",
                  "cannot prove truthiness of this value")

    def e_tpl(self, n, env, consts):
        parts = []
        for kind, val in n["parts"]:
            if kind == "str":
                if val:
                    parts.append(ache_str_js(val))
            else:
                parts.append(self.js_str_of(val, env, consts))
        if not parts:
            return '""'
        return "(" + " + ".join(parts) + ")"

    def e_array(self, n, env, consts):
        if not n["elts"]:
            self.diag(n, "empty-list",
                      "empty array needs an element type from "
                      "context (assignment site handles it)")
        t = self.type_hint(n, env)
        if t == "list-mixed":
            self.diag(n, "unsupported",
                      "mixed-type arrays are not converted")
        if t in ("list-void", "list-unknown") or \
                (t and t.startswith("list-list")):
            self.diag(n, "unsupported",
                      "nested arrays / arrays of undefined are "
                      "not converted")
        if t in ("list-float", "list-bool"):
            self.diag(n, "unsupported",
                      "%s arrays are not converted (Ache arrays "
                      "hold int or string elements today)"
                      % t[5:])
        vals = []
        for e in n["elts"]:
            v = self.expr(e, env, consts)
            if t == "list-float" and \
                    self.type_hint(e, env) == "int":
                v = "((%s) * 1.0)" % v
            vals.append(v)
        return "[" + ", ".join(vals) + "]"

    def _const_int(self, n):
        """Constant-fold a small integer exponent expression."""
        k = n["kind"]
        if k == "num" and not n["is_float"]:
            return n["value"]
        if k == "unary" and n["op"] in ("-", "+"):
            v = self._const_int(n["operand"])
            return -v if v is not None and n["op"] == "-" else v
        if k == "binop" and n["op"] in ("+", "-", "*", "**"):
            a = self._const_int(n["left"])
            b = self._const_int(n["right"])
            if a is None or b is None or abs(a) > 1000 or \
                    abs(b) > 1000:
                return None
            if n["op"] == "+":
                return a + b
            if n["op"] == "-":
                return a - b
            if n["op"] == "*":
                return a * b
            if b < 0 or b > 10:
                return None
            return a ** b
        return None

    def e_binop(self, n, env, consts):
        op = n["op"]
        if op in ("==", "!="):
            self.diag(n, "loose-equality",
                      "loose equality %s coerces types in JS; use "
                      "%s" % (op, op + "="))
        lt = self.type_hint(n["left"], env)
        rt = self.type_hint(n["right"], env)
        if lt == "void" or rt == "void":
            self.diag(n, "unsupported",
                      "a call that returns undefined in JS is "
                      "used as a value")
        if op in ("&&", "||"):
            if lt != "bool" or rt != "bool":
                self.diag(n, "ambiguous-truthiness",
                          "%s on non-boolean operands returns an "
                          "operand in JS, not a boolean; compare "
                          "explicitly" % op)
            return "(%s %s %s)" % (self.expr(n["left"], env, consts),
                                   op,
                                   self.expr(n["right"], env, consts))
        if op in ("===", "!=="):
            if (lt and lt.startswith("list-")) or \
                    (rt and rt.startswith("list-")):
                self.diag(n, "unsupported",
                          "array identity comparison is not "
                          "converted")
            if lt and rt and lt != rt and \
                    {lt, rt} != {"int", "float"}:
                # JS: always false/true for different types, but
                # both sides are still evaluated. Folding would
                # drop side effects, so refuse impure operands.
                if not (_is_pure(n["left"])
                        and _is_pure(n["right"])):
                    self.diag(n, "unsupported",
                              "strict equality between different "
                              "types with a side-effecting operand "
                              "is not converted (folding it would "
                              "drop the side effect)")
                return "false" if op == "===" else "true"
            l = self.expr(n["left"], env, consts)
            r = self.expr(n["right"], env, consts)
            if {lt, rt} == {"int", "float"}:
                if lt == "int":
                    l = "((%s) * 1.0)" % l
                else:
                    r = "((%s) * 1.0)" % r
            ache_op = "==" if op == "===" else "!="
            return "(%s %s %s)" % (l, ache_op, r)
        if op == "+" and (lt == "string" or rt == "string"):
            return "(%s + %s)" % (
                self.js_str_of(n["left"], env, consts),
                self.js_str_of(n["right"], env, consts))
        if op in ("<", "<=", ">", ">=") and lt == "string" \
                and rt == "string":
            self.diag(n, "unsupported",
                      "string ordering is not converted (JS "
                      "compares UTF-16 code units; Ache strings "
                      "are bytes)")
        if lt == "string" or rt == "string":
            self.diag(n, "unsupported",
                      "arithmetic on a string coerces in JS; "
                      "convert explicitly with Number()/parseInt()")
        if lt == "bool" or rt == "bool":
            self.diag(n, "unsupported",
                      "arithmetic on a boolean coerces in JS")
        if op == "**":
            e = self._const_int(n["right"])
            if e is None or not (0 <= e <= 64):
                self.diag(n, "unsupported",
                          "** only with a small non-negative "
                          "integer literal exponent")
            l = self.expr(n["left"], env, consts)
            if e == 0:
                # Still evaluate the base once for its side
                # effects, matching JS.
                if _is_pure(n["left"]):
                    return "1.0" if lt == "float" else "1"
                h = "pow_float" if lt == "float" else "pow_int"
                self.helpers.add(h)
                return "js_%s(%s, 0)" % (h, l)
            if e == 1:
                return l
            # A helper loop, not textual expansion: nested
            # (x**64)**64 expanded the base 4096 times and
            # deeper nesting grew the output exponentially.
            if lt == "int":
                self.helpers.add("pow_int")
                return "js_pow_int(%s, %d)" % (l, e)
            self.helpers.add("pow_float")
            return "js_pow_float(%s, %d)" % (l, e)
        l = self.expr(n["left"], env, consts)
        r = self.expr(n["right"], env, consts)
        if op == "/":
            return "((%s) * 1.0 / (%s))" % (l, r)
        if op == "%":
            if lt == "float" or rt == "float":
                self.diag(n, "unsupported",
                          "float % is not converted; use Math.trunc "
                          "arithmetic or integer remainder")
            if lt != "int" or rt != "int":
                self.diag(n, "ambiguous-type",
                          "cannot prove both % operands are ints")
            # JS % is truncating remainder, same as Ache int %.
            return "(%s %% %s)" % (l, r)
        if op in ("<", "<=", ">", ">=") and \
                (lt == "string") != (rt == "string"):
            self.diag(n, "unsupported",
                      "comparing a string with a number coerces "
                      "in JS")
        if op == "*" and lt == "int" and rt == "int" and \
                (self._neg_literal(n["left"])
                 or self._neg_literal(n["right"])):
            return "(((%s) * 1.0) * ((%s) * 1.0))" % (l, r)
        if op in ("+", "-", "*") and lt == "int" and rt == "int":
            # JS numbers are doubles: past 2^53 integer results
            # round instead of staying exact like Ache i64.
            # Checked helpers trap loudly instead of silently
            # diverging.
            helper = {"+" : "iadd", "-": "isub", "*": "imul"}[op]
            self.helpers.add(helper)
            return "js_%s(%s, %s)" % (helper, l, r)
        return "(%s %s %s)" % (l, op, r)

    def e_unary(self, n, env, consts):
        op = n["op"]
        if op == "!":
            return "(!%s)" % self.truthy(n["operand"], env, consts)
        t = self.type_hint(n["operand"], env)
        if t == "void":
            self.diag(n, "unsupported",
                      "a call that returns undefined in JS is "
                      "used as a value")
        v = self.expr(n["operand"], env, consts)
        if op == "-":
            if n["operand"]["kind"] == "num" and \
                    n["operand"]["value"] == 0 and \
                    not n["operand"]["is_float"]:
                return 'parse_float("-0.0")'
            if t == "float":
                # 0.0 - x loses -0; multiplication keeps it.
                return "((0.0 - 1.0) * (%s))" % v
            if t == "int":
                if n["operand"]["kind"] == "num":
                    return "(0 - %s)" % v
                # -x can be -0 in JS; float keeps the sign.
                return "((0.0 - 1.0) * ((%s) * 1.0))" % v
            self.diag(n, "ambiguous-type",
                      "cannot prove the type being negated")
        if op == "+":
            if t in ("int", "float"):
                return v
            self.diag(n, "unsupported",
                      "unary + coerces in JS; use Number()")
        self.diag(n, "unsupported", "unsupported unary operator")

    def _incdec(self, n, env, consts, statement=False):
        target = n["target"]
        if target["kind"] != "name":
            self.diag(n, "unsupported",
                      "++/-- only on a plain variable")
        if target["name"] in consts:
            self.diag(n, "const-reassign",
                      "assignment to const %r" % target["name"])
        t = self.type_hint(target, env)
        if statement:
            if t == "float":
                sign = "+=" if n["op"] == "++" else "-="
                return "%s %s 1.0" % (target["name"], sign)
            if t == "int":
                helper = "iadd" if n["op"] == "++" else "isub"
                self.helpers.add(helper)
                return "%s = js_%s(%s, 1)" % (
                    target["name"], helper, target["name"])
            self.diag(n, "ambiguous-type",
                      "cannot prove the type of %r for ++/--"
                      % target["name"])
        self.diag(n, "unsupported",
                  "++/-- as a value is not converted (evaluation "
                  "order); use it as a statement")

    def e_preinc(self, n, env, consts):
        return self._incdec(n, env, consts)

    def e_postinc(self, n, env, consts):
        return self._incdec(n, env, consts)

    def e_index(self, n, env, consts):
        ot = self.type_hint(n["obj"], env)
        self.require_int(n["index"], env, "an index")
        obj = self.expr(n["obj"], env, consts)
        idx = self.expr(n["index"], env, consts)
        if ot == "string":
            self.ascii_guard(n["obj"], "string indexing")
            self.helpers.add("char_at")
            return "js_char_at(%s, %s)" % (obj, idx)
        if ot and ot.startswith("list-"):
            return "%s[%s]" % (obj, idx)
        self.diag(n, "unsupported",
                  "indexing a value that is not a known array or "
                  "string")

    def e_member(self, n, env, consts):
        obj = n["obj"]
        if obj["kind"] == "name" and obj["name"] == "Math" and \
                not self.shadowed("Math", env):
            if n["name"] == "PI":
                return "3.141592653589793"
            if n["name"] == "E":
                return "2.718281828459045"
            self.diag(n, "unsupported",
                      "Math.%s is not converted" % n["name"])
        if n["name"] == "length":
            ot = self.type_hint(obj, env)
            if ot == "string":
                self.ascii_guard(obj, ".length")
                return "len(%s)" % self.expr(obj, env, consts)
            if ot and ot.startswith("list-"):
                return "len(%s)" % self.expr(obj, env, consts)
            self.diag(n, "unsupported",
                      ".length on a value that is not a known "
                      "string or array")
        self.diag(n, "unsupported",
                  "property .%s is not converted (objects are "
                  "unsupported)" % n["name"])

    def e_call(self, n, env, consts):
        f = n["func"]
        if f["kind"] == "member":
            return self.method_call(n, f, env, consts)
        if f["kind"] != "name":
            self.diag(n, "unsupported", "unsupported call target")
        name = f["name"]
        args = n["args"]
        # A user function shadows the JS builtin of the same name.
        if name in self.functions:
            ptypes, _ = self.functions[name]
            if len(args) != len(ptypes):
                self.diag(n, "arity",
                          "%s takes %d arguments; JS would fill "
                          "undefined, Ache will not"
                          % (name, len(ptypes)))
            vals = []
            for a, pt in zip(args, ptypes):
                at = self.type_hint(a, env)
                if at == "list-unknown" and pt.startswith("list-"):
                    vals.append("[]")
                    continue
                v = self.expr(a, env, consts)
                if pt == "float" and at == "int":
                    v = "((%s) * 1.0)" % v
                elif at is not None and at != pt:
                    self.diag(a, "ambiguous-type",
                              "passing a %s where %s needs a %s; "
                              "JS has one number type, Ache needs "
                              "the choice made explicit "
                              "(Math.floor/trunc)" % (at, name, pt))
                vals.append(v)
            return "%s(%s)" % (name, ", ".join(vals))
        if name in env or name in self.globals:
            self.diag(n, "unsupported",
                      "%r is a variable, not a function "
                      "(function values/closures are not "
                      "converted)" % name)
        if name == "require":
            self.diag(n, "unsupported-import",
                      "imports are not converted; inline the "
                      "dependency or convert it as its own "
                      "library first")
        if name in ("eval", "Symbol", "BigInt", "Date", "RegExp",
                    "Promise", "Map", "Set", "WeakMap", "WeakSet",
                    "Proxy", "Reflect"):
            self.diag(n, "unsupported",
                      "%s is not converted" % name)
        if name == "parseInt":
            if len(args) not in (1, 2):
                self.diag(n, "arity", "parseInt takes 1-2 arguments")
            self.require_string(args[0], env, "parseInt argument")
            radix = "0"
            if len(args) == 2:
                self.require_int(args[1], env, "parseInt radix")
                radix = self.expr(args[1], env, consts)
            self.helpers.add("parse_int")
            return "js_parse_int(%s, %s)" % (
                self.expr(args[0], env, consts), radix)
        if name == "parseFloat":
            if len(args) != 1:
                self.diag(n, "arity", "parseFloat takes 1 argument")
            self.require_string(args[0], env, "parseFloat argument")
            self.helpers.add("parse_float")
            return "js_parse_float(%s)" % \
                self.expr(args[0], env, consts)
        if name == "isNaN":
            self.diag(n, "unsupported",
                      "global isNaN coerces; use Number.isNaN")
        if name == "isFinite":
            self.diag(n, "unsupported",
                      "global isFinite coerces; use Number.isFinite")
        if name in ("String", "Number", "Boolean"):
            if len(args) != 1:
                self.diag(n, "arity", "%s takes 1 argument" % name)
        if name == "String":
            return self.js_str_of(args[0], env, consts)
        if name == "Number":
            t = self.type_hint(args[0], env)
            if t == "float":
                return self.expr(args[0], env, consts)
            if t == "int":
                return "((%s) * 1.0)" % self.expr(args[0], env, consts)
            if t == "bool":
                self.helpers.add("bool_int")
                return "js_bool_int(%s)" % \
                    self.expr(args[0], env, consts)
            self.diag(n, "unsupported",
                      "Number() on a string is not converted "
                      "(empty/hex/whitespace rules); use parseFloat")
        if name == "Boolean":
            return self.truthy(args[0], env, consts)
        if name in self.func_nodes:
            self.diag(n, "unsupported",
                      "calling user function %r in a global "
                      "initializer is not converted; move the "
                      "call into a statement" % name)
        self.diag(n, "unknown-call",
                  "call to unknown function %r" % name)

    def method_call(self, n, f, env, consts):
        obj, m, args = f["obj"], f["name"], n["args"]

        def ev(a):
            return self.expr(a, env, consts)

        if obj["kind"] == "name" and obj["name"] == "console" \
                and not self.shadowed("console", env):
            if m in ("log", "error"):
                if len(args) > 1 and \
                        self.type_hint(args[0], env) == "string":
                    # Node treats a leading string as a printf
                    # format (%s %d %% ...). Only a literal with
                    # no % at all is provably plain.
                    if not self._percent_free(args[0], env):
                        self.diag(n, "unsupported",
                                  "console.%s with a leading "
                                  "string that may contain "
                                  "%%-format specifiers is not "
                                  "converted; use a template "
                                  "literal" % m)
                if not args:
                    return 'print("")' if m == "log" \
                        else 'eprint("")'
                parts = [self.js_str_of(a, env, consts,
                                        console=True)
                         for a in args]
                joined = " + \" \" + ".join(parts) \
                    if len(parts) > 1 else parts[0]
                return "%s(%s)" % (
                    "print" if m == "log" else "eprint", joined)
            self.diag(n, "unsupported-method",
                      "console.%s is not converted" % m)
        if obj["kind"] == "name" and obj["name"] == "Math" and \
                not self.shadowed("Math", env):
            return self.math_call(n, m, args, env, consts)
        if obj["kind"] == "name" and obj["name"] == "Number" \
                and not self.shadowed("Number", env):
            if m in ("isNaN", "isFinite", "isInteger") and \
                    len(args) == 1:
                if self.type_hint(args[0], env) not in \
                        ("int", "float"):
                    self.diag(args[0], "ambiguous-type",
                              "Number.%s argument must be "
                              "provably a number" % m)
                v = ev(args[0])
                if self.type_hint(args[0], env) == "int":
                    v = "((%s) * 1.0)" % v
                if m == "isNaN":
                    return "is_nan(%s)" % v
                if m == "isFinite":
                    return "is_finite(%s)" % v
                self.helpers.add("is_integer")
                return "js_is_integer(%s)" % v
            self.diag(n, "unsupported-method",
                      "Number.%s is not converted" % m)
        if obj["kind"] == "name" and obj["name"] in (
                "Object", "Array", "JSON", "Reflect", "Promise") \
                and not self.shadowed(obj["name"], env):
            self.diag(n, "unsupported-method",
                      "%s.%s is not converted" % (obj["name"], m))
        split_allowed = False
        if m == "split":
            # Only the outermost split of a declaration
            # initializer gets the empty-receiver fixup; a split
            # nested in its receiver must not inherit it.
            split_allowed = getattr(self, "_split_ok", False)
            self._split_ok = False
        ot = self.type_hint(obj, env)
        o = ev(obj)
        if ot == "string":
            return self.string_method(n, o, m, args, env, consts,
                                      obj, split_allowed)
        if ot and ot.startswith("list-"):
            return self.array_method(n, o, ot, m, args, env, consts)
        if m == "toString" and ot in ("int", "float", "bool"):
            if args:
                self.diag(n, "unsupported",
                          "toString(radix) is not converted")
            return self.js_str_of(obj, env, consts)
        self.diag(n, "unsupported-method",
                  "method .%s() on a value of unknown type is not "
                  "converted" % m)

    def math_call(self, n, m, args, env, consts):
        def ev(a):
            return self.expr(a, env, consts)

        def as_float(a):
            if self.type_hint(a, env) not in ("int", "float"):
                self.diag(a, "ambiguous-type",
                          "Math.%s argument must be provably a "
                          "number (JS would coerce)" % m)
            v = ev(a)
            return "((%s) * 1.0)" % v if \
                self.type_hint(a, env) == "int" else v
        if m in ("floor", "ceil", "sqrt") and len(args) == 1:
            return "%s(%s)" % (m, as_float(args[0]))
        if m == "trunc" and len(args) == 1:
            self.helpers.add("trunc")
            return "js_trunc(%s)" % as_float(args[0])
        if m == "round" and len(args) == 1:
            self.helpers.add("round")
            return "js_round(%s)" % as_float(args[0])
        if m == "sign" and len(args) == 1:
            self.helpers.add("sign")
            return "js_sign(%s)" % as_float(args[0])
        if m == "abs" and len(args) == 1:
            if self.type_hint(args[0], env) not in ("int", "float"):
                self.diag(args[0], "ambiguous-type",
                          "Math.abs argument must be provably a "
                          "number")
            return "abs(%s)" % ev(args[0])
        if m in ("min", "max"):
            if not args:
                self.diag(n, "unsupported",
                          "Math.%s() with no arguments is %sInfinity"
                          % (m, "" if m == "min" else "-"))
            ats = [self.type_hint(a, env) for a in args]
            if any(t not in ("int", "float") for t in ats):
                self.diag(n, "ambiguous-type",
                          "Math.%s arguments must be provably "
                          "numbers" % m)
            if all(t == "int" for t in ats):
                vals = [ev(a) for a in args]
                out = vals[0]
                for v in vals[1:]:
                    out = "%s(%s, %s)" % (m, out, v)
                return out
            # Mixed/float: NaN must propagate and -0/+0 must
            # resolve the JS way; Ache min/max do neither.
            self.helpers.add(m + "_float")
            vals = [as_float(a) for a in args]
            out = vals[0]
            for v in vals[1:]:
                out = "js_%s_float(%s, %s)" % (m, out, v)
            return out
        if m == "pow" and len(args) == 2:
            fake = node("binop", n["line"], op="**",
                        left=args[0], right=args[1])
            return self.e_binop(fake, env, consts)
        if m == "random":
            self.diag(n, "unsupported",
                      "Math.random is not converted "
                      "(nondeterministic; differential testing "
                      "could not verify it)")
        self.diag(n, "unsupported-method",
                  "Math.%s is not converted (no Ache builtin)"
                  % m)

    def string_method(self, n, o, m, args, env, consts,
                      obj_node=None, split_allowed=False):
        def ev(a):
            return self.expr(a, env, consts)
        simple = {
            "toUpperCase": "upper(%s)", "toLowerCase": "lower(%s)",
            "trim": "trim(%s)",
        }
        if m in simple and not args:
            self.ascii_guard(obj_node, "." + m + "()")
            return simple[m] % o
        if m in ("includes", "startsWith", "endsWith") and \
                len(args) == 1:
            self.require_string(args[0], env, "." + m + "() argument")
            fn = {"includes": "contains",
                  "startsWith": "starts_with",
                  "endsWith": "ends_with"}[m]
            return "%s(%s, %s)" % (fn, o, ev(args[0]))
        if m == "indexOf":
            self.ascii_guard(obj_node, ".indexOf()")
            if len(args) == 1:
                self.require_string(args[0], env, "indexOf argument")
                return "index_of(%s, %s)" % (o, ev(args[0]))
            if len(args) == 2:
                self.require_string(args[0], env, "indexOf argument")
                self.require_int(args[1], env, "indexOf position")
                self.helpers.add("index_of_from")
                return "js_index_of_from(%s, %s, %s)" % (
                    o, ev(args[0]), ev(args[1]))
        if m == "lastIndexOf" and len(args) == 1:
            self.ascii_guard(obj_node, ".lastIndexOf()")
            self.require_string(args[0], env, "lastIndexOf argument")
            return "last_index_of(%s, %s)" % (o, ev(args[0]))
        if m in ("slice", "substring") and len(args) <= 2:
            self.ascii_guard(obj_node, "." + m + "()")
            for a in args:
                self.require_int(a, env, m + " bound")
            self.helpers.add(m)
            a = ev(args[0]) if args else "0"
            b = ev(args[1]) if len(args) > 1 else "2147483647"
            return "js_%s(%s, %s, %s)" % (m, o, a, b)
        if m == "charAt" and len(args) == 1:
            self.ascii_guard(obj_node, ".charAt()")
            self.require_int(args[0], env, "charAt index")
            self.helpers.add("char_at")
            return "js_char_at(%s, %s)" % (o, ev(args[0]))
        if m == "charCodeAt" and len(args) == 1:
            self.ascii_guard(obj_node, ".charCodeAt()")
            self.require_int(args[0], env, "charCodeAt index")
            self.helpers.add("char_code_at")
            return "js_char_code_at(%s, %s)" % (o, ev(args[0]))
        if m == "split" and len(args) == 1:
            if args[0]["kind"] != "str" or args[0]["value"] == "":
                self.diag(n, "unsupported",
                          "split needs a non-empty string literal "
                          "separator")
            if not split_allowed:
                self.diag(n, "unsupported",
                          "split is only converted as a variable "
                          "initializer (empty-string receiver "
                          "fixup); assign it first")
            return "split(%s, %s)" % (o, ev(args[0]))
        if m == "replace" and len(args) == 2:
            self.require_string(args[0], env, "replace pattern")
            if args[1]["kind"] != "str":
                self.diag(n, "unsupported",
                          "replace replacement must be a string "
                          "literal ($-patterns cannot be proven "
                          "absent otherwise)")
            if "$" in args[1]["value"]:
                self.diag(n, "unsupported",
                          "replace with $-patterns is not converted")
            self.helpers.add("replace_first")
            return "js_replace_first(%s, %s, %s)" % (
                o, ev(args[0]), ev(args[1]))
        if m == "replaceAll" and len(args) == 2:
            self.require_string(args[0], env, "replaceAll pattern")
            if args[1]["kind"] != "str":
                self.diag(n, "unsupported",
                          "replaceAll replacement must be a "
                          "string literal ($-patterns cannot be "
                          "proven absent otherwise)")
            if "$" in args[1]["value"]:
                self.diag(n, "unsupported",
                          "replaceAll with $-patterns is not "
                          "converted")
            self.helpers.add("replace_all")
            return "js_replace_all(%s, %s, %s)" % (
                o, ev(args[0]), ev(args[1]))
        if m == "repeat" and len(args) == 1:
            self.require_int(args[0], env, "repeat count")
            self.helpers.add("repeat")
            return "js_repeat(%s, %s)" % (o, ev(args[0]))
        if m in ("padStart", "padEnd") and 1 <= len(args) <= 2:
            self.ascii_guard(obj_node, "." + m + "()")
            self.require_int(args[0], env, m + " length")
            pad = '" "'
            if len(args) == 2:
                if args[1]["kind"] != "str" or \
                        len(args[1]["value"]) == 0:
                    self.diag(n, "unsupported",
                              "%s pad must be a non-empty string "
                              "literal" % m)
                pad = ache_str_js(args[1]["value"])
            fn = "pad_left" if m == "padStart" else "pad_right"
            return "%s(%s, %s, %s)" % (fn, o, ev(args[0]), pad)
        if m == "concat":
            parts = [o] + [self.js_str_of(a, env, consts)
                           for a in args]
            return "(" + " + ".join(parts) + ")"
        if m == "toString" and not args:
            return o
        self.diag(n, "unsupported-method",
                  "string method .%s() is not converted" % m)

    def array_method(self, n, o, ot, m, args, env, consts):
        if m in ("push", "pop") and \
                n["func"]["obj"]["kind"] != "name":
            self.diag(n, "unsupported",
                      "%s() on a non-variable receiver is not "
                      "converted; assign it to a variable first"
                      % m)
        if m in ("push", "pop", "sort", "reverse") and \
                n["func"]["obj"]["kind"] == "name" and \
                n["func"]["obj"]["name"] in getattr(
                    self, "_param_lists", set()):
            self.diag(n, "container-boundary",
                      "parameter %r is a read-only array view; "
                      "JS mutation would be visible to the caller"
                      % n["func"]["obj"]["name"])
        def ev(a):
            return self.expr(a, env, consts)
        if m == "push" and len(args) == 1:
            at = self.type_hint(args[0], env)
            if at is not None and at != ot[5:]:
                self.diag(args[0], "ambiguous-type",
                          "pushing a %s onto a %s array; JS "
                          "arrays are heterogeneous, Ache arrays "
                          "are not" % (at, ot[5:]))
            return "push(%s, %s)" % (o, ev(args[0]))
        if m == "pop" and not args:
            return "pop(%s)" % o
        if m == "join" and len(args) <= 1:
            if args:
                self.require_string(args[0], env, "join separator")
            if ot != "list-string":
                self.diag(n, "unsupported",
                          "join on a non-string array coerces "
                          "elements in JS; convert explicitly")
            sep = ev(args[0]) if args else '","'
            return "join(%s, %s)" % (o, sep)
        if m == "sort":
            if args:
                self.diag(n, "unsupported",
                          "sort with a comparator callback is not "
                          "converted; write the comparison loop")
            if ot == "list-string":
                # Statement sort on a variable is emitted by
                # stmt() as an inline UTF-16-order loop; JS
                # sort() returns the array and a helper cannot
                # sort through an immutable array parameter,
                # so value use is refused here.
                if n["func"]["obj"]["kind"] != "name":
                    self.diag(n, "unsupported",
                              "sort() on a non-variable receiver "
                              "is not converted; assign it to a "
                              "variable first")
                self.diag(n, "unsupported",
                          "sort() used as a value is not "
                          "converted; sort as a statement, "
                          "then use the array")
            self.diag(n, "unsupported",
                      "default sort() on numbers is lexicographic "
                      "in JS ([10, 9] stays [10, 9]); that trap "
                      "is not converted silently — write the "
                      "numeric sort loop explicitly")
        if m == "reverse" and not args:
            if getattr(self, "_stmt_call", None) is not n:
                self.diag(n, "unsupported",
                          "reverse() used as a value is not "
                          "converted; reverse as a statement, "
                          "then use the array")
            if n["func"]["obj"]["kind"] != "name":
                self.diag(n, "unsupported",
                          "reverse() on a non-variable "
                          "receiver is not converted; assign "
                          "it to a variable first")
            return "reverse(%s)" % o
        if m in ("includes", "indexOf", "map", "filter", "reduce",
                 "forEach", "find", "some", "every", "slice",
                 "splice", "concat", "flat"):
            self.diag(n, "container-boundary",
                      "array .%s() needs a container parameter or "
                      "a callback, which Ache cannot express yet; "
                      "write the explicit loop" % m)
        self.diag(n, "unsupported-method",
                  "array method .%s() is not converted" % m)

    # ---------- statements ----------
    def block_lines(self, stmts, env, consts, indent):
        lines = []
        for s in stmts:
            lines.extend(self.stmt(s, env, consts, indent))
        return lines

    def body_lines(self, s, env, consts, indent):
        if s["kind"] == "block":
            return self.block_lines(s["body"], dict(env),
                                    set(consts), indent)
        return self.stmt(s, env, consts, indent)

    def _own_continue(self, s):
        """A continue that targets this loop, not a nested one."""
        if isinstance(s, list):
            return any(self._own_continue(x) for x in s)
        if not isinstance(s, dict):
            return False
        if s["kind"] == "continue":
            return True
        if s["kind"] in ("while", "dowhile", "for", "forof"):
            return False
        return any(self._own_continue(v) for v in s.values()
                   if isinstance(v, (dict, list)))

    def loop_body_lines(self, s, env, consts, indent):
        self._loop_depth += 1
        try:
            return self.body_lines(s, env, consts, indent)
        finally:
            self._loop_depth -= 1

    def stmt(self, s, env, consts, indent):
        pad = "    " * indent
        k = s["kind"]
        if k == "empty":
            return []
        if k == "block":
            return self.block_lines(s["body"], dict(env),
                                    set(consts), indent)
        if k == "decl":
            lines = []
            for name, init, line in s["decls"]:
                if name in RESERVED:
                    self.diag(s, "reserved-name",
                              "name %r collides with an Ache "
                              "builtin/keyword" % name)
                if init is None:
                    self.diag(s, "unsupported",
                              "declaration of %r without an "
                              "initializer (undefined) is not "
                              "converted" % name)
                lines += self.declare(name, init, s["const"], env,
                                      consts, pad, s)
            return lines
        if k == "exprstmt":
            v = s["value"]
            if v["kind"] in ("preinc", "postinc"):
                return [pad + self._incdec(v, env, consts,
                                           statement=True)]
            if v["kind"] == "assign":
                return self.assign_stmt(v, env, consts, pad)
            if v["kind"] == "call" and \
                    v["func"]["kind"] == "member" and \
                    v["func"]["name"] == "sort" and \
                    not v["args"] and \
                    v["func"]["obj"]["kind"] == "name" and \
                    self.type_hint(v["func"]["obj"], env) == \
                    "list-string":
                # JS sorts strings by UTF-16 code units;
                # Ache sort_strings is byte order, which
                # inverts astral characters against high-BMP
                # ones. Inline insertion sort at the call
                # site (a helper cannot mutate through an
                # immutable array parameter), preserving
                # aliasing.
                if v["func"]["obj"]["name"] in getattr(
                        self, "_param_lists", set()):
                    self.diag(v, "container-boundary",
                              "parameter %r is a read-only "
                              "array view; JS mutation would "
                              "be visible to the caller"
                              % v["func"]["obj"]["name"])
                self.helpers.add("utf16_cmp")
                seq = getattr(self, "_sort_seq", 0) + 1
                self._sort_seq = seq
                xs = self.expr(v["func"]["obj"], env, consts)
                i = "js_sort_i_%d" % seq
                j = "js_sort_j_%d" % seq
                val = "js_sort_v_%d" % seq
                return [
                    "%slet mut %s = 1" % (pad, i),
                    "%swhile %s < len(%s) {" % (pad, i, xs),
                    "%s    let %s = %s[%s]" % (pad, val, xs, i),
                    "%s    let mut %s = %s" % (pad, j, i),
                    "%s    while (%s > 0) && "
                    "(js_utf16_cmp(%s[%s - 1], %s) > 0) {"
                    % (pad, j, xs, j, val),
                    "%s        %s[%s] = %s[%s - 1]"
                    % (pad, xs, j, xs, j),
                    "%s        %s = %s - 1" % (pad, j, j),
                    "%s    }" % pad,
                    "%s    %s[%s] = %s" % (pad, xs, j, val),
                    "%s    %s = %s + 1" % (pad, i, i),
                    "%s}" % pad,
                ]
            self._stmt_call = v
            try:
                return [pad + self.expr(v, env, consts)]
            finally:
                self._stmt_call = None
        if k == "if":
            lines = ["%sif %s {" % (
                pad, self.truthy(s["cond"], env, consts))]
            lines += self.body_lines(s["then"], env, consts,
                                     indent + 1)
            if s["otherwise"] is not None:
                if s["otherwise"]["kind"] == "if":
                    sub = self.stmt(s["otherwise"], env, consts,
                                    indent)
                    sub[0] = pad + "} else " + sub[0].strip()
                    lines += sub
                    return lines
                lines.append(pad + "} else {")
                lines += self.body_lines(s["otherwise"], env, consts,
                                         indent + 1)
            lines.append(pad + "}")
            return lines
        if k == "while":
            lines = ["%swhile %s {" % (
                pad, self.truthy(s["cond"], env, consts))]
            lines += self.loop_body_lines(s["body"], env, consts,
                                          indent + 1)
            lines.append(pad + "}")
            return lines
        if k == "dowhile":
            if self._own_continue(s["body"]):
                self.diag(s, "unsupported",
                          "continue inside do-while is not "
                          "converted")
            lines = [pad + "while true {"]
            lines += self.loop_body_lines(s["body"], env, consts,
                                          indent + 1)
            lines.append("%s    if !%s {" % (
                pad, self.truthy(s["cond"], env, consts)))
            lines.append(pad + "        break")
            lines.append(pad + "    }")
            lines.append(pad + "}")
            return lines
        if k == "for":
            return self.for_lines(s, env, consts, indent, pad)
        if k == "forof":
            return self.forof_lines(s, env, consts, indent, pad)
        if k == "return":
            if not self._in_function:
                self.diag(s, "syntax",
                          "return outside a function "
                          "(SyntaxError in JS)")
            if s["value"] is None:
                # Ache would read a following expression as the
                # returned value; wrap the bare return.
                return [pad + "if true {", pad + "    return",
                        pad + "}"]
            vt = self.type_hint(s["value"], env)
            if vt == "void":
                self.diag(s, "unsupported",
                          "returning a call that returns "
                          "undefined in JS")
            v = self.expr(s["value"], env, consts)
            ret = getattr(self, "_cur_ret", None)
            if ret == "float" and vt == "int":
                v = "((%s) * 1.0)" % v
            elif ret is not None and vt is not None and vt != ret:
                self.diag(s, "ambiguous-type",
                          "returning a %s from a function whose "
                          "other returns are %s" % (vt, ret))
            return ["%sreturn %s" % (pad, v)]
        if k in ("break", "continue"):
            if self._loop_depth == 0:
                self.diag(s, "syntax",
                          "%s outside a loop (SyntaxError in JS)"
                          % k)
            return [pad + k]
        self.diag(s, "unsupported", "unsupported statement %s" % k)

    def declare(self, name, init, const, env, consts, pad, stmt_node):
        if init["kind"] == "array" and not init["elts"]:
            elem = self._empty_array_elem(name, stmt_node)
            if elem in ("float", "bool"):
                self.diag(stmt_node, "unsupported",
                          "%s arrays are not converted (Ache "
                          "arrays hold int or string elements "
                          "today)" % elem)
            env[name] = "list-" + elem
            if const:
                consts.add(name)
            # Ache [] is an int array; [string] annotates the
            # string case. No seed element, so a global empty
            # array is correct before main runs too.
            if elem == "string":
                return ["%slet mut %s: [string] = []" % (pad, name)]
            return ["%slet mut %s = []" % (pad, name)]
        t = self.type_hint(init, env)
        is_split = init["kind"] == "call" and \
            init["func"]["kind"] == "member" and \
            init["func"]["name"] == "split"
        if is_split:
            self._split_ok = True
        if t == "list-mixed":
            self.diag(init, "unsupported",
                      "mixed-type arrays are not converted")
        if t is None or t == "void":
            self.expr(init, env, consts)  # surface its diagnostic
            self.diag(init, "ambiguous-type",
                      "cannot infer type of %r from its "
                      "initializer" % name)
        v = self.expr(init, env, consts)
        self._split_ok = False
        env[name] = t
        if is_split:
            # JS "".split(",") is [""], Ache split gives [].
            fixup = ["%sif len(%s) == 0 {" % (pad, name),
                     "%s    push(%s, \"\")" % (pad, name),
                     "%s}" % pad]
            if const:
                consts.add(name)
            if pad == "":
                self._global_fixups.extend([
                    "    if len(%s) == 0 {" % name,
                    "        push(%s, \"\")" % name,
                    "    }"])
                return ["let mut %s = %s" % (name, v)]
            return ["%slet mut %s = %s" % (pad, name, v)] + fixup
        if init["kind"] == "name" and init["name"] in getattr(
                self, "_param_lists", set()):
            self._param_lists.add(name)
            consts.add(name)
            return ["%slet %s = %s" % (pad, name, v)]
        if const:
            consts.add(name)
            if t.startswith("list-"):
                # JS const fixes the binding, not the contents;
                # Ache needs let mut for element writes. The
                # converter still refuses source reassignment.
                return ["%slet mut %s = %s" % (pad, name, v)]
            return ["%slet %s = %s" % (pad, name, v)]
        return ["%slet mut %s = %s" % (pad, name, v)]

    def _empty_array_elem(self, name, stmt_node):
        # Evidence from push(name, literal) in the enclosing scope
        # was collected before conversion (self._push_evidence).
        ev = self._push_evidence.get(name, set())
        if len(ev) == 1:
            return ev.pop()
        self.diag(stmt_node, "empty-list",
                  "empty array %r: element type cannot be proven "
                  "from push() calls" % name)

    def assign_stmt(self, n, env, consts, pad=""):
        target, op, value = n["target"], n["op"], n["value"]
        if op != "=" and target["kind"] == "index" and \
                not (_is_pure(target["obj"])
                     and _is_pure(target["index"])):
            # xs[f()] += v would evaluate f() twice.
            self.diag(n, "unsupported",
                      "compound assignment through a "
                      "side-effecting index is not converted; "
                      "assign the index to a variable first")
        if op != "=":
            fake = node("binop", n["line"], op=op[0], left=target,
                        right=value)
            value = fake
        if target["kind"] == "name":
            name = target["name"]
            if name in consts:
                self.diag(n, "const-reassign",
                          "assignment to const %r" % name)
            if name not in env and name not in self.globals:
                self.diag(n, "unknown-name",
                          "assignment to undeclared %r (implicit "
                          "globals are not converted)" % name)
            v = self.expr(value, env, consts)
            tt = env.get(name) or self.globals.get(name)
            vt = self.type_hint(value, env)
            if tt == "float" and vt == "int":
                v = "((%s) * 1.0)" % v
            elif tt and vt and tt != vt:
                self.diag(n, "ambiguous-type",
                          "assignment changes the type of %r from "
                          "%s to %s; JS allows it, Ache does not"
                          % (name, tt, vt))
            return ["%s%s = %s" % (pad, name, v)]
        if target["kind"] == "index":
            if target["obj"]["kind"] == "name" and \
                    target["obj"]["name"] in getattr(
                        self, "_param_lists", set()):
                self.diag(n, "container-boundary",
                          "parameter %r is a read-only array view"
                          % target["obj"]["name"])
            ot = self.type_hint(target["obj"], env)
            if not (ot and ot.startswith("list-")):
                self.diag(n, "unsupported",
                          "index assignment only on known arrays "
                          "(strings are immutable; objects are "
                          "unsupported)")
            self.require_int(target["index"], env, "an index")
            if self._neg_literal(target["index"]):
                self.diag(n, "unsupported",
                          "negative index assignment sets a "
                          "property in JS, not an element; it is "
                          "not converted")
            vt = self.type_hint(value, env)
            if vt is not None and vt != ot[5:]:
                self.diag(n, "ambiguous-type",
                          "assigning a %s into a %s array; JS "
                          "arrays are heterogeneous, Ache arrays "
                          "are not" % (vt, ot[5:]))
            # JS extends the array when the index equals the
            # length (xs[xs.length] = v appends); Ache index
            # assignment traps there, and a helper cannot push
            # through an immutable array parameter. Expand at
            # the statement site, binding obj/index/value once
            # in JS evaluation order. A sparse index (i > len)
            # or a negative one falls into the else branch and
            # traps, where JS would create holes / a property.
            while True:
                self._tmp_counter = \
                    getattr(self, "_tmp_counter", 0) + 1
                base = "__set%d" % self._tmp_counter
                names = (base, base + "_i", base + "_v")
                if all(nm not in env and nm not in self.globals
                       and nm not in self.functions
                       for nm in names):
                    break
            obj, idx, val = names
            return [
                "%slet mut %s = %s" % (
                    pad, obj,
                    self.expr(target["obj"], env, consts)),
                "%slet %s = %s" % (
                    pad, idx,
                    self.expr(target["index"], env, consts)),
                "%slet %s = %s" % (
                    pad, val, self.expr(value, env, consts)),
                "%sif %s == len(%s) {" % (pad, idx, obj),
                "%s    push(%s, %s)" % (pad, obj, val),
                "%s} else {" % pad,
                "%s    %s[%s] = %s" % (pad, obj, idx, val),
                "%s}" % pad,
            ]
        if target["kind"] == "member":
            self.diag(n, "unsupported",
                      "property assignment is not converted "
                      "(objects are unsupported)")
        self.diag(n, "unsupported", "unsupported assignment target")

    def for_lines(self, s, env, consts, indent, pad):
        env = dict(env)
        consts = set(consts)
        lines = []
        if s["init"] is not None:
            lines += self.stmt(s["init"], env, consts, indent)
        cond = self.truthy(s["cond"], env, consts) \
            if s["cond"] is not None else "true"
        lines.append("%swhile %s {" % (pad, cond))
        # continue must run the update: refuse if body uses it.
        if s["update"] is not None and self._own_continue(s["body"]):
            self.diag(s, "unsupported",
                      "continue inside a for loop with an "
                      "update clause is not converted; use "
                      "while with an explicit increment")
        lines += self.loop_body_lines(s["body"], env, consts,
                                      indent + 1)
        if s["update"] is not None:
            u = s["update"]
            ipad = "    " * (indent + 1)
            if u["kind"] in ("preinc", "postinc"):
                lines.append(ipad + self._incdec(
                    u, env, consts, statement=True))
            elif u["kind"] == "assign":
                lines += self.assign_stmt(u, env, consts, ipad)
            else:
                lines.append(ipad + self.expr(u, env, consts))
        lines.append(pad + "}")
        return lines

    def forof_lines(self, s, env, consts, indent, pad):
        it_t = self.type_hint(s["iterable"], env)
        env = dict(env)
        consts = set(consts)
        if it_t == "string":
            self.ascii_guard(s["iterable"], "for-of over a string")
            elem_t = "string"
        elif it_t and it_t.startswith("list-"):
            elem_t = it_t[5:]
        else:
            self.diag(s, "unsupported",
                      "for-of over a value that is not a known "
                      "array or string")
        # JS for-of is a live iterator over the array object the
        # iterable evaluated to: pushes through any alias (or a
        # called function) extend it, reassigning the variable
        # does not retarget it. Ache `for x in xs` fixes the
        # length at entry, so bind the source once (arrays alias
        # in Ache) and index it live. The index increments before
        # the body so `continue` still advances.
        while True:
            self._tmp_counter = getattr(self, "_tmp_counter", 0) + 1
            src_name = "__src%d" % self._tmp_counter
            idx = "__idx%d" % self._tmp_counter
            if src_name not in env and idx not in env and \
                    src_name not in self.globals and \
                    idx not in self.globals and \
                    src_name not in self.functions and \
                    idx not in self.functions:
                break
        src = self.expr(s["iterable"], env, consts)
        env[s["name"]] = elem_t
        if s["const"]:
            consts.add(s["name"])
        assigned = any(
            (n["kind"] == "assign" and n["target"]["kind"] == "name"
             and n["target"]["name"] == s["name"])
            or (n["kind"] in ("preinc", "postinc")
                and n["target"]["kind"] == "name"
                and n["target"]["name"] == s["name"])
            for n in walk(s["body"]))
        mut = "mut " if assigned and not s["const"] else ""
        if it_t == "string":
            elem = "slice(%s, %s, %s + 1)" % (src_name, idx, idx)
        else:
            elem = "%s[%s]" % (src_name, idx)
        lines = ["%slet %s = %s" % (pad, src_name, src),
                 "%slet mut %s = 0" % (pad, idx),
                 "%swhile %s < len(%s) {" % (pad, idx, src_name),
                 "%s    let %s%s = %s" % (pad, mut, s["name"], elem),
                 "%s    %s = js_iadd(%s, 1)" % (pad, idx, idx)]
        self.helpers.add("iadd")
        lines += self.loop_body_lines(s["body"], env, consts,
                                      indent + 1)
        lines.append(pad + "}")
        return lines

    # ---------- top level ----------
    HELPERS = {
        "num_str": [
            "fn js_num_str(x: float) -> string {",
            "    if is_nan(x) {",
            "        return \"NaN\"",
            "    }",
            "    if is_inf(x) {",
            "        if x > 0.0 {",
            "            return \"Infinity\"",
            "        }",
            "        return \"-Infinity\"",
            "    }",
            "    if x == 0.0 {",
            "        return \"0\"",
            "    }",
            "    let mut s = str_float(x)",
            "    let mut sign = \"\"",
            "    if starts_with(s, \"-\") {",
            "        sign = \"-\"",
            "        s = slice(s, 1, len(s))",
            "    }",
            "    let mut exp = 0",
            "    let ei = index_of(s, \"e\")",
            "    if ei >= 0 {",
            "        exp = parse_int(slice(s, ei + 1, len(s)))",
            "        s = slice(s, 0, ei)",
            "    }",
            "    let dot = index_of(s, \".\")",
            "    let mut digits = s",
            "    let mut n = len(s) + exp",
            "    if dot >= 0 {",
            "        digits = slice(s, 0, dot) + slice(s, dot + 1, len(s))",
            "        n = dot + exp",
            "    }",
            "    while (len(digits) > 1) && (byte_at(digits, 0) == 48) {",
            "        digits = slice(digits, 1, len(digits))",
            "        n -= 1",
            "    }",
            "    while (len(digits) > 1) && (byte_at(digits, len(digits) - 1) == 48) {",
            "        digits = slice(digits, 0, len(digits) - 1)",
            "    }",
            "    let k = len(digits)",
            "    if (k <= n) && (n <= 21) {",
            "        return sign + digits + repeat(\"0\", n - k)",
            "    }",
            "    if (0 < n) && (n <= 21) {",
            "        return sign + slice(digits, 0, n) + \".\" + slice(digits, n, k)",
            "    }",
            "    if (0 - 6 < n) && (n <= 0) {",
            "        return sign + \"0.\" + repeat(\"0\", 0 - n) + digits",
            "    }",
            "    let mut mant = slice(digits, 0, 1)",
            "    if k > 1 {",
            "        mant = mant + \".\" + slice(digits, 1, k)",
            "    }",
            "    let e = n - 1",
            "    if e >= 0 {",
            "        return sign + mant + \"e+\" + str(e)",
            "    }",
            "    return sign + mant + \"e\" + str(e)",
            "}",
            "",
        ],
        "bool_str": [
            "fn js_bool_str(b: bool) -> string {",
            "    if b {",
            "        return \"true\"",
            "    }",
            "    return \"false\"",
            "}",
            "",
        ],
        "bool_int": [
            "fn js_bool_int(b: bool) -> float {",
            "    if b {",
            "        return 1.0",
            "    }",
            "    return 0.0",
            "}",
            "",
        ],
        "trunc": [
            "fn js_trunc(x: float) -> float {",
            "    if x >= 0.0 {",
            "        return floor(x)",
            "    }",
            "    return ceil(x)",
            "}",
            "",
        ],
        "round": [
            "fn js_round(x: float) -> float {",
            "    let f = floor(x)",
            "    let mut r = f",
            "    if x - f >= 0.5 {",
            "        r = f + 1.0",
            "    }",
            "    if (r == 0.0) && ((x < 0.0) || "
            "((x == 0.0) && ((1.0 / x) < 0.0))) {",
            "        return (0.0 - 1.0) * 0.0",
            "    }",
            "    return r",
            "}",
            "",
        ],
        "sign": [
            "fn js_sign(x: float) -> float {",
            "    if is_nan(x) {",
            "        return x",
            "    }",
            "    if x > 0.0 {",
            "        return 1.0",
            "    }",
            "    if x < 0.0 {",
            "        return 0.0 - 1.0",
            "    }",
            "    return x",
            "}",
            "",
        ],
        "index_of_from": [
            "fn js_index_of_from(s: string, p: string, start: int) -> int {",
            "    let mut i = start",
            "    if i < 0 {",
            "        i = 0",
            "    }",
            "    if i > len(s) {",
            "        i = len(s)",
            "    }",
            "    return index_of_from(s, p, i)",
            "}",
            "",
        ],
        "replace_all": [
            "fn js_replace_all(s: string, from: string, to: string) -> string {",
            "    if len(from) > 0 {",
            "        return replace(s, from, to)",
            "    }",
            "    let mut out = to",
            "    let mut i = 0",
            "    while i < len(s) {",
            "        out = out + slice(s, i, i + 1) + to",
            "        i += 1",
            "    }",
            "    return out",
            "}",
            "",
        ],
        "char_at": [
            "fn js_char_at(s: string, i: int) -> string {",
            "    if (i < 0) || (i >= len(s)) {",
            "        return \"\"",
            "    }",
            "    return slice(s, i, i + 1)",
            "}",
            "",
        ],
        "slice": [
            "fn js_slice(s: string, a: int, b: int) -> string {",
            "    let n = len(s)",
            "    let mut lo = a",
            "    let mut hi = b",
            "    if hi < 0 {",
            "        hi = n + hi",
            "    }",
            "    if lo < 0 {",
            "        lo = n + lo",
            "    }",
            "    if lo < 0 {",
            "        lo = 0",
            "    }",
            "    if hi > n {",
            "        hi = n",
            "    }",
            "    if lo > n {",
            "        lo = n",
            "    }",
            "    if hi < lo {",
            "        return \"\"",
            "    }",
            "    return slice(s, lo, hi)",
            "}",
            "",
        ],
        "substring": [
            "fn js_substring(s: string, a: int, b: int) -> string {",
            "    let n = len(s)",
            "    let mut lo = a",
            "    let mut hi = b",
            "    if lo < 0 {",
            "        lo = 0",
            "    }",
            "    if hi < 0 {",
            "        hi = 0",
            "    }",
            "    if lo > n {",
            "        lo = n",
            "    }",
            "    if hi > n {",
            "        hi = n",
            "    }",
            "    if hi < lo {",
            "        let t = lo",
            "        lo = hi",
            "        hi = t",
            "    }",
            "    return slice(s, lo, hi)",
            "}",
            "",
        ],
        "replace_first": [
            "fn js_replace_first(s: string, from: string, "
            "to: string) -> string {",
            "    if len(from) == 0 {",
            "        return to + s",
            "    }",
            "    let i = index_of(s, from)",
            "    if i < 0 {",
            "        return s",
            "    }",
            "    return slice(s, 0, i) + to + "
            "slice(s, i + len(from), len(s))",
            "}",
            "",
        ],
        "parse_int": [
            "fn js_parse_int(s: string, radix: int) -> int {",
            "    let n = len(s)",
            "    let mut i = 0",
            "    while (i < n) && is_space(byte_at(s, i)) {",
            "        i += 1",
            "    }",
            "    let mut neg = false",
            "    if (i < n) && (byte_at(s, i) == 45) {",
            "        neg = true",
            "        i += 1",
            "    } else {",
            "        if (i < n) && (byte_at(s, i) == 43) {",
            "            i += 1",
            "        }",
            "    }",
            "    let mut base = radix",
            "    if (base == 0) || (base == 16) {",
            "        if (i + 1 < n) && (byte_at(s, i) == 48) && "
            "((byte_at(s, i + 1) == 120) || "
            "(byte_at(s, i + 1) == 88)) {",
            "            base = 16",
            "            i += 2",
            "        }",
            "    }",
            "    if base == 0 {",
            "        base = 10",
            "    }",
            "    if (base < 2) || (base > 36) {",
            "        eprint(\"parseInt: radix out of range "
            "(JS NaN)\")",
            "        exit(1)",
            "    }",
            "    let mut value = 0",
            "    let mut any = false",
            "    while i < n {",
            "        let c = byte_at(s, i)",
            "        let mut d = 0 - 1",
            "        if (c >= 48) && (c <= 57) {",
            "            d = c - 48",
            "        }",
            "        if (c >= 97) && (c <= 122) {",
            "            d = c - 87",
            "        }",
            "        if (c >= 65) && (c <= 90) {",
            "            d = c - 55",
            "        }",
            "        if (d < 0) || (d >= base) {",
            "            break",
            "        }",
            "        if value > (9007199254740992 - d) / base {",
            "            eprint(\"parseInt: result beyond 2^53 "
            "(JS would round)\")",
            "            exit(1)",
            "        }",
            "        value = value * base + d",
            "        any = true",
            "        i += 1",
            "    }",
            "    if !any {",
            "        eprint(\"parseInt: no digits (JS NaN)\")",
            "        exit(1)",
            "    }",
            "    if neg {",
            "        return 0 - value",
            "    }",
            "    return value",
            "}",
            "",
        ],
        "parse_float": [
            "fn js_parse_float(s: string) -> float {",
            "    let n = len(s)",
            "    let mut i = 0",
            "    while (i < n) && is_space(byte_at(s, i)) {",
            "        i += 1",
            "    }",
            "    let start = i",
            "    if (i < n) && ((byte_at(s, i) == 45) || "
            "(byte_at(s, i) == 43)) {",
            "        i += 1",
            "    }",
            "    if slice(s, i, n) == \"Infinity\" || "
            "starts_with(slice(s, i, n), \"Infinity\") {",
            "        if (start < n) && (byte_at(s, start) == 45) {",
            "            return (0.0 - 1.0) / 0.0",
            "        }",
            "        return 1.0 / 0.0",
            "    }",
            "    let mut digits = 0",
            "    while (i < n) && is_digit(byte_at(s, i)) {",
            "        i += 1",
            "        digits += 1",
            "    }",
            "    if (i < n) && (byte_at(s, i) == 46) {",
            "        i += 1",
            "        while (i < n) && is_digit(byte_at(s, i)) {",
            "            i += 1",
            "            digits += 1",
            "        }",
            "    }",
            "    if digits == 0 {",
            "        eprint(\"parseFloat: no digits (JS NaN)\")",
            "        exit(1)",
            "    }",
            "    if (i < n) && ((byte_at(s, i) == 101) || "
            "(byte_at(s, i) == 69)) {",
            "        let mut j = i + 1",
            "        if (j < n) && ((byte_at(s, j) == 45) || "
            "(byte_at(s, j) == 43)) {",
            "            j += 1",
            "        }",
            "        let mut edigits = 0",
            "        while (j < n) && is_digit(byte_at(s, j)) {",
            "            j += 1",
            "            edigits += 1",
            "        }",
            "        if edigits > 0 {",
            "            i = j",
            "        }",
            "    }",
            "    return parse_float(slice(s, start, i))",
            "}",
            "",
        ],
        "console_str": [
            "fn js_console_str(x: float) -> string {",
            "    if (x == 0.0) && ((1.0 / x) < 0.0) {",
            "        return \"-0\"",
            "    }",
            "    return js_num_str(x)",
            "}",
            "",
        ],
        "is_integer": [
            "fn js_is_integer(x: float) -> bool {",
            "    return is_finite(x) && (x == floor(x))",
            "}",
            "",
        ],
        "min_float": [
            "fn js_min_float(a: float, b: float) -> float {",
            "    if is_nan(a) {",
            "        return a",
            "    }",
            "    if is_nan(b) {",
            "        return b",
            "    }",
            "    if (a == 0.0) && (b == 0.0) {",
            "        if ((1.0 / a) < 0.0) || ((1.0 / b) < 0.0) {",
            "            return (0.0 - 1.0) * 0.0",
            "        }",
            "        return 0.0",
            "    }",
            "    return min(a, b)",
            "}",
            "",
        ],
        "max_float": [
            "fn js_max_float(a: float, b: float) -> float {",
            "    if is_nan(a) {",
            "        return a",
            "    }",
            "    if is_nan(b) {",
            "        return b",
            "    }",
            "    if (a == 0.0) && (b == 0.0) {",
            "        if ((1.0 / a) > 0.0) || ((1.0 / b) > 0.0) {",
            "            return 0.0",
            "        }",
            "        return (0.0 - 1.0) * 0.0",
            "    }",
            "    return max(a, b)",
            "}",
            "",
        ],
        "char_code_at": [
            "fn js_char_code_at(s: string, i: int) -> float {",
            "    if (i < 0) || (i >= len(s)) {",
            "        return 0.0 / 0.0",
            "    }",
            "    return byte_at(s, i) * 1.0",
            "}",
            "",
        ],
        "repeat": [
            "fn js_repeat(s: string, n: int) -> string {",
            "    if n < 0 {",
            "        eprint(\"repeat: negative count "
            "(JS RangeError)\")",
            "        exit(1)",
            "    }",
            "    return repeat(s, n)",
            "}",
            "",
        ],
        "iadd": [
            "fn js_iadd(a: int, b: int) -> int {",
            "    let r = a + b",
            "    if (r > 9007199254740992) || "
            "(r < 0 - 9007199254740992) {",
            "        eprint(\"integer result beyond 2^53 "
            "(JS would round)\")",
            "        exit(1)",
            "    }",
            "    return r",
            "}",
            "",
        ],
        "isub": [
            "fn js_isub(a: int, b: int) -> int {",
            "    let r = a - b",
            "    if (r > 9007199254740992) || "
            "(r < 0 - 9007199254740992) {",
            "        eprint(\"integer result beyond 2^53 "
            "(JS would round)\")",
            "        exit(1)",
            "    }",
            "    return r",
            "}",
            "",
        ],
        "utf16_units": [
            "fn js_utf16_units(s: string) -> [int] {",
            "    let mut out = [0]",
            "    clear(out)",
            "    let mut i = 0",
            "    while i < len(s) {",
            "        let b = byte_at(s, i)",
            "        let mut cp = b",
            "        let mut step = 1",
            "        if (b >= 240) && (i + 3 < len(s)) {",
            "            cp = (b - 240) * 262144 + "
            "(byte_at(s, i + 1) - 128) * 4096 + "
            "(byte_at(s, i + 2) - 128) * 64 + "
            "(byte_at(s, i + 3) - 128)",
            "            step = 4",
            "        } else if (b >= 224) && (i + 2 < len(s)) {",
            "            cp = (b - 224) * 4096 + "
            "(byte_at(s, i + 1) - 128) * 64 + "
            "(byte_at(s, i + 2) - 128)",
            "            step = 3",
            "        } else if (b >= 192) && (i + 1 < len(s)) {",
            "            cp = (b - 192) * 64 + "
            "(byte_at(s, i + 1) - 128)",
            "            step = 2",
            "        }",
            "        if cp >= 65536 {",
            "            push(out, 55296 + (cp - 65536) / 1024)",
            "            push(out, 56320 + (cp - 65536) % 1024)",
            "        } else {",
            "            push(out, cp)",
            "        }",
            "        i = i + step",
            "    }",
            "    return out",
            "}",
            "",
        ],
        "utf16_cmp": [
            "fn js_utf16_cmp(a: string, b: string) -> int {",
            "    let ua = js_utf16_units(a)",
            "    let ub = js_utf16_units(b)",
            "    let mut i = 0",
            "    while (i < len(ua)) && (i < len(ub)) {",
            "        if ua[i] != ub[i] {",
            "            return ua[i] - ub[i]",
            "        }",
            "        i = i + 1",
            "    }",
            "    return len(ua) - len(ub)",
            "}",
            "",
        ],
        "pow_int": [
            "fn js_pow_int(base: int, e: int) -> int {",
            "    let mut r = 1",
            "    let mut i = 0",
            "    while i < e {",
            "        r = js_imul(r, base)",
            "        i = i + 1",
            "    }",
            "    return r",
            "}",
            "",
        ],
        "pow_float": [
            "fn js_pow_float(base: float, e: int) -> float {",
            "    let mut r = 1.0",
            "    let mut i = 0",
            "    while i < e {",
            "        r = r * base",
            "        i = i + 1",
            "    }",
            "    return r",
            "}",
            "",
        ],
        "imul": [
            "fn js_imul(a: int, b: int) -> int {",
            "    if (a != 0) && (b != 0) {",
            "        let aa = abs(a)",
            "        let bb = abs(b)",
            "        if aa > 9007199254740992 / bb {",
            "            eprint(\"integer result beyond 2^53 "
            "(JS would round)\")",
            "            exit(1)",
            "        }",
            "    }",
            "    return a * b",
            "}",
            "",
        ],
    }

    def run(self):
        try:
            toks = tokenize(self.source)
            depth = 0
            for t in toks:
                if t.kind == "op" and t.value in ("(", "[", "{"):
                    depth += 1
                    if depth > 200:
                        raise RefuseDiag(
                            t.line, "syntax",
                            "nesting deeper than 200 is not "
                            "converted")
                elif t.kind == "op" and t.value in (")", "]", "}"):
                    depth -= 1
            body = Parser(toks).program()
        except RefuseDiag as e:
            return {"ok": False, "ache_code": None,
                    "diagnostics": [e.diag.as_dict()]}
        try:
            return self._run(body)
        except Refuse:
            return {"ok": False, "ache_code": None,
                    "diagnostics": [d.as_dict() for d in self.diags]}

    def _run(self, body):
        self.rename_scopes(body)
        funcs = [s for s in body if s["kind"] == "func"]
        others = [s for s in body if s["kind"] != "func"]
        for fn in funcs:
            if fn["name"] in self.func_nodes:
                self.diag(fn, "unsupported",
                          "duplicate function %r (JS would keep "
                          "the last; refusing to guess)"
                          % fn["name"])
            if fn["name"] in RESERVED:
                self.diag(fn, "reserved-name",
                          "function name %r is reserved in Ache"
                          % fn["name"])
            self.func_nodes[fn["name"]] = fn
        # Push evidence for empty arrays, by variable name.
        self._push_evidence = {}
        name_types = {}
        for n in walk(body):
            if n["kind"] == "decl":
                for nm, init, _l in n["decls"]:
                    if init is not None:
                        t = self.type_hint(init, name_types)
                        if t:
                            name_types[nm] = t
        for n in walk(body):
            if n["kind"] == "call" and \
                    n["func"]["kind"] == "member" and \
                    n["func"]["name"] == "push" and \
                    n["func"]["obj"]["kind"] == "name" and n["args"]:
                t = self.type_hint(n["args"][0], name_types)
                if t in ("int", "float", "string", "bool"):
                    self._push_evidence.setdefault(
                        n["func"]["obj"]["name"], set()).add(t)
        # Call-site literal evidence for parameters.
        call_evidence = {}
        for n in walk(body):
            if n["kind"] == "call" and n["func"]["kind"] == "name" \
                    and n["func"]["name"] in self.func_nodes:
                for idx, a in enumerate(n["args"]):
                    t = self.type_hint(a, name_types)
                    if t in ("int", "float", "string", "bool") or (t and t.startswith("list-") and t != "list-unknown"):
                        call_evidence.setdefault(
                            (n["func"]["name"], idx), set()).add(t)
        # Globals first (declarations among top-level statements).
        global_lines = []
        main_stmts = []
        genv, gconsts = {}, set()
        declared_at = {}
        split_globals = set()
        for idx, s in enumerate(others):
            if s["kind"] == "decl":
                for name, init, line in s["decls"]:
                    if name in declared_at:
                        self.diag(s, "unsupported",
                                  "duplicate declaration of %r"
                                  % name)
                    declared_at[name] = idx
                    if init is not None and any(
                            n["kind"] == "name"
                            and n["name"] in split_globals
                            for n in walk(init)):
                        self.diag(s, "unsupported",
                                  "global initializer reads %r, "
                                  "whose split() empty-string fixup "
                                  "runs at the start of main; move "
                                  "the read into a statement"
                                  % name)
                    if init is not None and any(
                            j < idx for j, _ in main_stmts) and \
                            any(n["kind"] == "call" or
                                (n["kind"] == "name" and
                                 n["name"] in declared_at and
                                 n["name"] != name)
                                for n in walk(init)):
                        self.diag(s, "unsupported",
                                  "global initializer after "
                                  "top-level statements would be "
                                  "reordered before them in Ache; "
                                  "move it above")
                    if init is not None and \
                            init["kind"] == "call" and \
                            init["func"]["kind"] == "member" and \
                            init["func"]["name"] == "split":
                        split_globals.add(name)
                global_lines += self.stmt(s, genv, gconsts, 0)
            else:
                main_stmts.append((idx, s))
        self.globals = dict(genv)
        self.global_consts = set(gconsts)
        # Top-level use before declaration would be TDZ in JS and
        # silently fine after hoisting globals in Ache: refuse.
        for idx, s in main_stmts:
            for n in walk(s):
                if n["kind"] == "name" and \
                        n["name"] in declared_at and \
                        declared_at[n["name"]] > idx:
                    self.diag(n, "unsupported",
                              "%r is used before its declaration "
                              "(temporal dead zone)" % n["name"])
        # A function called before a global it reads is declared
        # hits the TDZ in JS; Ache globals are hoisted, so refuse.
        fn_refs = {}
        fn_calls = {}
        for fn in funcs:
            fn_refs[fn["name"]] = {
                n["name"] for n in walk(fn["body"])
                if n["kind"] == "name" and n["name"] in declared_at}
            fn_calls[fn["name"]] = {
                n["func"]["name"] for n in walk(fn["body"])
                if n["kind"] == "call"
                and n["func"]["kind"] == "name"
                and n["func"]["name"] in self.func_nodes}
        for idx, s in main_stmts:
            callees = [n["func"]["name"] for n in walk(s)
                       if n["kind"] == "call"
                       and n["func"]["kind"] == "name"
                       and n["func"]["name"] in self.func_nodes]
            seen = set()
            stack = list(callees)
            while stack:
                cur = stack.pop()
                if cur in seen:
                    continue
                seen.add(cur)
                for gname in fn_refs.get(cur, ()):
                    if declared_at[gname] > idx:
                        self.diag(s, "unsupported",
                                  "%s reads %r before its "
                                  "declaration (temporal dead "
                                  "zone)" % (cur, gname))
                stack.extend(fn_calls.get(cur, ()))
        # Signatures: params, then returns (two rounds so calls
        # between functions resolve).
        envs = {}
        pending = list(funcs)
        while pending:
            progressed = False
            for fn in list(pending):
                # Call-site evidence from already-inferred callers.
                extra = {}
                for caller in funcs:
                    cenv = envs.get(caller["name"], {})
                    for n in walk(caller["body"]):
                        if n["kind"] == "call" and \
                                n["func"]["kind"] == "name" and \
                                n["func"]["name"] == fn["name"]:
                            for idx, a in enumerate(n["args"]):
                                t = self.type_hint(a, cenv)
                                if t in ("int", "float", "string",
                                         "bool") or (t and t.startswith("list-") and t != "list-unknown"):
                                    extra.setdefault(idx, set()).add(t)
                merged = dict(call_evidence)
                for idx, ts in extra.items():
                    merged.setdefault((fn["name"], idx),
                                      set()).update(ts)
                try:
                    ptypes, env = self.infer_params(fn, merged)
                except Refuse:
                    self.diags.pop()
                    continue
                envs[fn["name"]] = env
                self.functions[fn["name"]] = (ptypes, None)
                pending.remove(fn)
                progressed = True
            if not progressed:
                # Re-run the first pending function to surface
                # its diagnostic.
                self.infer_params(pending[0], call_evidence)
        for round_no in range(len(funcs) + 2):
            for fn in funcs:
                ret = self.infer_return(
                    fn, envs[fn["name"]],
                    final=(round_no == len(funcs) + 1))
                ptypes = self.functions[fn["name"]][0]
                self.functions[fn["name"]] = (ptypes, ret)
        lines = list(global_lines)
        if global_lines:
            lines.append("")
        for fn in funcs:
            lines += self.convert_function(fn, envs[fn["name"]])
        env, consts = {}, set(self.global_consts)
        self._cur_ret = None
        self._in_function = False
        lines.append("fn main() {")
        lines.extend(self._global_fixups)
        for _, s in main_stmts:
            lines += self.stmt(s, env, consts, 1)
        lines += ["}", ""]
        if "pow_int" in self.helpers:
            self.helpers.add("imul")
        if "utf16_cmp" in self.helpers:
            self.helpers.add("utf16_units")
        helper_lines = []
        for h in sorted(self.helpers):
            helper_lines += self.HELPERS[h]
        code = "\n".join(helper_lines + lines).rstrip() + "\n"
        return {"ok": True, "ache_code": code, "diagnostics": []}

    def convert_function(self, fn, env):
        ptypes, ret = self.functions[fn["name"]]
        env = dict(env)
        sig = ", ".join("%s: %s" % (p, "[%s]" % t[5:]
                        if t.startswith("list-") else t)
                        for p, t in zip(fn["params"], ptypes))
        header = "fn %s(%s)%s {" % (
            fn["name"], sig, (" -> " + ret) if ret else "")
        assigned = set()
        for n in walk(fn["body"]):
            if n["kind"] == "assign" and \
                    n["target"]["kind"] == "name":
                assigned.add(n["target"]["name"])
            if n["kind"] in ("preinc", "postinc") and \
                    n["target"]["kind"] == "name":
                assigned.add(n["target"]["name"])
        for p, t in zip(fn["params"], ptypes):
            if t.startswith("list-") and p in assigned:
                self.diag(fn, "container-boundary",
                          "read-only array parameter %r cannot "
                          "be reassigned" % p)
        self._param_lists = {p for p, t in zip(fn["params"], ptypes)
                             if t.startswith("list-")}
        shadow = ["    let mut %s = %s" % (p, p)
                  for p in fn["params"] if p in assigned]
        self._cur_ret = ret
        self._in_function = True
        try:
            body = shadow + self.block_lines(
                fn["body"], env, set(self.global_consts), 1)
        finally:
            self._in_function = False
        self._cur_ret = None
        return [header] + body + ["}", ""]


STRING_METHODS = {
    "toUpperCase", "toLowerCase", "trim", "includes", "startsWith",
    "endsWith", "indexOf", "lastIndexOf", "slice", "substring",
    "charAt", "charCodeAt", "split", "replace", "replaceAll",
    "repeat", "padStart", "padEnd", "concat",
}


def convert_javascript(source, name="library"):
    return JsConverter(source, name).run()
