"""C -> Ache conversion engine.

Implementation behind the MCP ``convert_library`` tool (language
``c``). Deliberately not a user-facing CLI: agents call it through
the MCP server in ``server.py`` (see docs/mcp.md).

Contract: convert what is provably equivalent, refuse the rest with
per-line diagnostics. Never emit silently-wrong code.

Pinned target profile: LP64 (char 8 signed, short 16, int 32,
long/long long 64; unsigned 64-bit, including size_t, is
refused), IEEE double. Narrow integer types are
carried in the converter and normalized to their C width after
every operation, so ``int`` overflow wraps at 32 bits exactly like
the differential runtime compiled with ``cc -std=c11 -O2 -fwrapv``.
``bool`` is an int 0/1. ``char *`` is an Ache string value;
pointers beyond string/array idioms are refused. Division by zero
and bad shift counts trap (exit 1) instead of C undefined
behavior. ``printf`` float formatting is exact (round-half-even
on the binary value), never shortest-repr based.
"""

import re

KEYWORDS = {
    "auto", "break", "case", "char", "const", "continue", "default",
    "do", "double", "else", "enum", "extern", "float", "for",
    "goto", "if", "inline", "int", "long", "register", "restrict",
    "return", "short", "signed", "sizeof", "static", "struct",
    "switch", "typedef", "union", "unsigned", "void", "volatile",
    "while", "_Bool", "_Complex", "_Atomic", "_Generic",
}
RESERVED = {
    "fn", "let", "mut", "if", "else", "while", "for", "in", "return",
    "break", "continue", "struct", "enum", "match", "true", "false",
    "and", "or", "not",
    "print", "eprint", "len", "push", "pop", "insert", "remove_at",
    "clear", "truncate", "swap", "slice", "str", "chr", "join",
    "split", "fields", "upper", "lower", "trim", "contains",
    "starts_with", "ends_with", "index_of", "last_index_of",
    "replace", "repeat", "map_new", "map_get", "map_has", "map_set",
    "map_len", "map_keys", "sort", "sort_strings", "reverse", "abs",
    "min", "max", "floor", "ceil", "sqrt", "parse_int",
    "parse_float", "str_float", "byte_at", "exit", "arg",
    "arg_count", "is_nan", "is_inf", "is_finite", "count",
    "pad_left", "pad_right", "trim_chars", "append_file",
    "write_file", "read_file", "write_bytes", "append_bytes", "to_bytes",
    "from_bytes", "is_digit", "is_alpha", "is_space", "copy",
    "index_of_from", "ends_with", "starts_with", "env_get",
    "env_has", "read_line", "read_stdin", "sort_strings",
}
RESERVED |= {"map_remove", "is_upper", "is_lower", "is_hex_digit", "map_get_or", "to_int", "to_float", "parse_int_or", "parse_float_or", "round", "trunc", "strip_prefix", "strip_suffix", "split_once", "rsplit_once", "trim_start", "trim_end", "lines", "env_set", "env_unset", "cwd", "chdir", "pid", "make_executable", "now_ms", "monotonic_ms", "sleep_ms", "gcd", "lcm", "clamp", "signum", "pow_int", "capitalize", "is_alnum", "list_dir", "path_join", "path_dir", "path_base", "path_ext", "path_stem", "file_exists", "is_dir", "is_file", "file_size", "file_readable", "mkdir", "mkdir_all", "remove_file", "rename_file", "copy_file", "map_values", "read_bytes", "random_bytes", "remove_dir", "arena_mark", "arena_reset", "arena_promote", "file_mode", "is_symlink", "set_file_mode", "umask_set", "proc_run", "send", "recv", "close", "map", "Option", "Result", "Ok", "Err", "void", "never", "array", "rlimit_get", "rlimit_set", "peak_rss_bytes", "cpu_time_ms", "symlink_create", "fifo_create", "map_get_opt",
    "int", "float", "bool", "string"}
INCLUDES = {
    "stdio.h", "stdlib.h", "string.h", "math.h", "stdbool.h",
    "stdint.h", "stddef.h", "limits.h", "ctype.h", "assert.h",
    "inttypes.h",
}
# Predefined constants (LP64 profile).
PREDEFINED = {
    "NULL": ("null", None), "EOF": ("i32s", -1),
    "EXIT_SUCCESS": ("i32s", 0), "EXIT_FAILURE": ("i32s", 1),
    "INT_MAX": ("i32s", 2147483647),
    "INT_MIN": ("i32s", -2147483648),
    "UINT_MAX": ("i32u", 4294967295),
    "LONG_MAX": ("i64s", 9223372036854775807),
    "LONG_MIN": ("i64s", -9223372036854775808),
    "LLONG_MAX": ("i64s", 9223372036854775807),
    "LLONG_MIN": ("i64s", -9223372036854775808),
    "CHAR_BIT": ("i32s", 8), "CHAR_MAX": ("i32s", 127),
    "CHAR_MIN": ("i32s", -128), "SCHAR_MAX": ("i32s", 127),
    "UCHAR_MAX": ("i32s", 255), "SHRT_MAX": ("i32s", 32767),
    "SHRT_MIN": ("i32s", -32768), "USHRT_MAX": ("i32s", 65535),
    "true": ("bool", 1), "false": ("bool", 0),
    "M_PI": ("double", 3.141592653589793),
    "M_E": ("double", 2.718281828459045),
    "INFINITY": ("double", float("inf")),
    "NAN": ("double", float("nan")),
}
INT_TYPES = {"bool", "i8s", "i8u", "i16s", "i16u", "i32s", "i32u",
             "i64s"}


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


def _is_byte_marker(ch):
    # Escape-decoded bytes >= 0x80 are carried as lone surrogates
    # U+DC80..U+DCFF so they are not confused with a source
    # character whose UTF-8 encoding is two bytes.
    return 0xDC80 <= ord(ch) <= 0xDCFF


def byte_len(s):
    n = 0
    for ch in s:
        if _is_byte_marker(ch):
            n += 1
        else:
            n += len(ch.encode("utf-8", "surrogatepass"))
    return n


def ache_str(s):
    """Ache expression for a C string value. Plain text stays a
    literal; bytes that a literal cannot spell (control bytes,
    escape-decoded high bytes) become from_bytes([...]) segments
    joined with +. NUL never reaches here (refused earlier)."""
    parts = []
    out = []
    raw = []

    def flush_text():
        if out:
            parts.append('"' + "".join(out) + '"')
            out.clear()

    def flush_raw():
        if raw:
            parts.append("from_bytes([%s])"
                         % ", ".join(str(b) for b in raw))
            raw.clear()

    for ch in s:
        if _is_byte_marker(ch):
            flush_text()
            raw.append(ord(ch) - 0xDC00)
        elif ord(ch) < 0x20 and ch not in "\n\t\r" \
                or ord(ch) == 0x7F:
            flush_text()
            raw.append(ord(ch))
        else:
            flush_raw()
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
    flush_text()
    flush_raw()
    if not parts:
        return '""'
    if len(parts) == 1:
        return parts[0]
    return "(" + " + ".join(parts) + ")"


class Tok:
    __slots__ = ("kind", "val", "line")

    def __init__(self, kind, val, line):
        self.kind = kind
        self.val = val
        self.line = line

    def __repr__(self):
        return "Tok(%s,%r,%d)" % (self.kind, self.val, self.line)


OPS = ["<<=", ">>=", "...", "->", "++", "--", "<<", ">>", "<=",
       ">=", "==", "!=", "&&", "||", "+=", "-=", "*=", "/=", "%=",
       "&=", "|=", "^=", "+", "-", "*", "/", "%", "&", "|", "^",
       "!", "~", "<", ">", "=", "(", ")", "[", "]", "{", "}", ",",
       ".", ":", ";", "?"]

ESCAPES = {"n": "\n", "t": "\t", "r": "\r", "\\": "\\", '"': '"',
           "'": "'", "a": "\a", "b": "\b", "f": "\f", "v": "\v",
           "?": "?"}


def _decode_escape(src, i, line, diags):
    """src[i] is the char after backslash. Returns (text, next_i)."""
    if i >= len(src):
        diags.append(Diag(line, "syntax", "trailing backslash"))
        return "", i
    e = src[i]
    if e in ESCAPES:
        return ESCAPES[e], i + 1
    if e == "x":
        j = i + 1
        while j < len(src) and src[j] in "0123456789abcdefABCDEF":
            j += 1
        if j == i + 1:
            diags.append(Diag(line, "syntax", "bad \\x escape"))
            return "?", i + 1
        v = int(src[i + 1:j], 16) & 0xFF
        return (chr(0xDC00 + v) if v >= 0x80 else chr(v)), j
    if e in "01234567":
        j = i
        while j < len(src) and j < i + 3 and src[j] in "01234567":
            j += 1
        v = int(src[i:j], 8) & 0xFF
        return (chr(0xDC00 + v) if v >= 0x80 else chr(v)), j
    if e in ("u", "U"):
        ndig = 4 if e == "u" else 8
        digits = src[i + 1:i + 1 + ndig]
        if len(digits) == ndig and all(
                c in "0123456789abcdefABCDEF" for c in digits):
            v = int(digits, 16)
            if v > 0x10FFFF or 0xD800 <= v <= 0xDFFF:
                diags.append(Diag(line, "syntax",
                                  "bad universal character name"))
                return "?", i + 1 + ndig
            return chr(v), i + 1 + ndig
        diags.append(Diag(line, "syntax",
                          "bad universal character name"))
        return "?", i + 1
    diags.append(Diag(line, "syntax",
                      "unknown escape \\%s" % e))
    return e, i + 1


# Total tokens (string bodies count by length) one file may
# produce by object-like macro expansion. Nested doubling
# macros otherwise expand exponentially from a tiny source.
MACRO_EXPANSION_LIMIT = 100000


def _expand_macro(name, macros, line, hidden, budget, diags):
    out = []
    for bt in macros[name]:
        if budget[0] <= 0:
            if not budget[1]:
                budget[1] = True
                diags.append(Diag(
                    line, "unsupported",
                    "macro expansion exceeds %d tokens; "
                    "expand the macros by hand or split the "
                    "file" % MACRO_EXPANSION_LIMIT))
            return out
        if bt.kind == "id" and bt.val in macros \
                and bt.val not in hidden:
            out.extend(_expand_macro(bt.val, macros, line,
                                     hidden | {bt.val},
                                     budget, diags))
        else:
            budget[0] -= 1 + (len(bt.val)
                              if isinstance(bt.val, str)
                              else 0)
            out.append(Tok(bt.kind, bt.val, line))
    return out


def tokenize(src, diags, expand=True):
    """Returns (tokens, includes, macros). Preprocessor lines are
    consumed here and object-like macros expand in place, at the
    point of use: a use before its #define stays an identifier
    (and is refused downstream as undeclared), a redefinition
    only affects later uses, and a macro body is rescanned with
    the macros in force at the use, with self-reference hidden
    exactly like C's blue paint. Macro bodies themselves are
    tokenized with expand=False."""
    toks = []
    includes = []
    macros = {}
    macro_budget = [MACRO_EXPANSION_LIMIT, False]
    i = 0
    line = 1
    n = len(src)
    line_start = True
    while i < n:
        c = src[i]
        if c == "\n":
            line += 1
            i += 1
            line_start = True
            continue
        if c in " \t\r":
            i += 1
            continue
        if src.startswith("//", i):
            while i < n and src[i] != "\n":
                i += 1
            continue
        if src.startswith("/*", i):
            j = src.find("*/", i + 2)
            if j < 0:
                diags.append(Diag(line, "syntax",
                                  "unterminated comment"))
                break
            line += src.count("\n", i, j)
            i = j + 2
            continue
        if c == "#" and line_start:
            j = i
            parts = []
            while True:
                k = src.find("\n", j)
                if k < 0:
                    k = n
                seg = src[j:k]
                if seg.endswith("\\") and k < n:
                    parts.append(seg[:-1])
                    line += 1
                    j = k + 1
                    continue
                parts.append(seg)
                j = k
                break
            directive = "".join(parts)[1:].strip()
            _preproc(directive, line, diags, includes, macros)
            i = j
            continue
        if c == "\\" and i + 1 < n and src[i + 1] == "\n":
            line += 1
            i += 2
            continue
        line_start = False
        if c == '"':
            start = line
            i += 1
            out = []
            while i < n and src[i] != '"':
                if src[i] == "\n":
                    diags.append(Diag(start, "syntax",
                                      "unterminated string literal"))
                    break
                if src[i] == "\\" and i + 1 < n \
                        and src[i + 1] == "\n":
                    line += 1
                    i += 2
                elif src[i] == "\\":
                    text, i = _decode_escape(src, i + 1, line, diags)
                    out.append(text)
                else:
                    out.append(src[i])
                    i += 1
            i += 1
            text = "".join(out)
            if "\0" in text:
                diags.append(Diag(
                    start, "string-nul",
                    "string literal contains a NUL byte; Ache "
                    "strings cannot hold NUL"))
            toks.append(Tok("str", text, start))
            continue
        if c == "'":
            start = line
            i += 1
            if i < n and src[i] == "\\":
                text, i = _decode_escape(src, i + 1, line, diags)
                if text and _is_byte_marker(text[0]):
                    val = ord(text[0]) - 0xDC00
                else:
                    val = ord(text[0]) if text else 0
            elif i < n:
                val = ord(src[i])
                i += 1
            else:
                val = 0
            if i < n and src[i] == "'":
                i += 1
            else:
                diags.append(Diag(
                    start, "unsupported",
                    "multi-character literal is not converted"))
                while i < n and src[i] not in "'\n":
                    i += 1
                if i < n and src[i] == "'":
                    i += 1
            toks.append(Tok("char", val, start))
            continue
        if c.isdigit() or (c == "." and i + 1 < n
                           and src[i + 1].isdigit()):
            start = line
            j = i
            is_float = False
            if src.startswith(("0x", "0X"), i):
                j = i + 2
                while j < n and src[j] in \
                        "0123456789abcdefABCDEF":
                    j += 1
                if j < n and src[j] in ".pP":
                    is_float = True
                    while j < n and (src[j].isalnum()
                                     or src[j] in ".+-"):
                        j += 1
            else:
                while j < n and (src[j].isdigit() or src[j] == "."):
                    if src[j] == ".":
                        if j + 1 < n and src[j + 1] == ".":
                            break
                        is_float = True
                    j += 1
                if j < n and src[j] in "eE":
                    k = j + 1
                    if k < n and src[k] in "+-":
                        k += 1
                    if k < n and src[k].isdigit():
                        is_float = True
                        j = k
                        while j < n and src[j].isdigit():
                            j += 1
            suffix = ""
            while j < n and src[j] in "uUlLfF":
                suffix += src[j].lower()
                j += 1
            toks.append(Tok("float" if is_float else "int",
                            (src[i:j - len(suffix)], suffix), start))
            i = j
            continue
        if c == "_" or (c.isascii() and c.isalpha()):
            j = i
            while j < n and (src[j] == "_"
                             or (src[j].isascii()
                                 and src[j].isalnum())):
                j += 1
            name = src[i:j]
            if expand and name in macros:
                toks.extend(_expand_macro(
                    name, macros, line, {name},
                    macro_budget, diags))
            else:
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
    return toks, includes, macros


def _preproc(directive, line, diags, includes, macros):
    if not directive:
        return
    parts = directive.split(None, 1)
    word = parts[0]
    rest = parts[1].strip() if len(parts) > 1 else ""
    if word == "include":
        m = re.match(r"<([^>]+)>", rest)
        if m:
            includes.append((m.group(1), line))
        else:
            diags.append(Diag(
                line, "unsupported-import",
                "quoted #include is not converted; single file "
                "only, inline the header"))
    elif word == "define":
        m = re.match(r"([A-Za-z_]\w*)(\(([^)]*)\))?\s*(.*)$",
                     rest, re.S)
        if not m:
            diags.append(Diag(line, "syntax", "bad #define"))
            return
        name, parens, _params, body = m.groups()
        if parens is not None:
            diags.append(Diag(
                line, "unsupported",
                "function-like macro %s is not converted; write "
                "a function" % name))
            return
        sub_diags = []
        body_toks, _, _ = tokenize(body, sub_diags, expand=False)
        for d in sub_diags:
            diags.append(Diag(line, d.code, d.message))
        macros[name] = [t for t in body_toks if t.kind != "eof"]
        for t in macros[name]:
            t.line = line
    elif word == "undef":
        m = re.match(r"([A-Za-z_]\w*)", rest)
        if m:
            macros.pop(m.group(1), None)
        else:
            diags.append(Diag(line, "syntax", "bad #undef"))
    elif word in ("ifdef", "ifndef", "if", "elif", "else", "endif",
                  "pragma", "error"):
        diags.append(Diag(
            line, "unsupported",
            "#%s is not converted; resolve the configuration "
            "before converting" % word))
    else:
        diags.append(Diag(line, "unsupported",
                          "#%s is not converted" % word))


def expand_macros(toks, macros):
    # Expansion happens in tokenize, at the point of use.
    return toks


def node(kind, line, **kw):
    d = {"kind": kind, "line": line}
    d.update(kw)
    return d


TYPE_WORDS = {
    "void", "char", "short", "int", "long", "signed", "unsigned",
    "float", "double", "bool", "_Bool", "const", "static",
    "extern", "inline", "register", "restrict", "volatile",
    "typedef", "struct", "enum", "union", "size_t", "ssize_t",
    "ptrdiff_t", "int8_t", "int16_t", "int32_t", "int64_t",
    "uint8_t", "uint16_t", "uint32_t", "uint64_t", "intptr_t",
    "uintptr_t", "FILE",
}


class Parser:
    def __init__(self, toks, diags, typedef_names):
        self.toks = toks
        self.pos = 0
        self.diags = diags
        self.typedef_names = typedef_names

    def peek(self, ahead=0):
        i = min(self.pos + ahead, len(self.toks) - 1)
        return self.toks[i]

    def next(self):
        t = self.toks[self.pos]
        if self.pos < len(self.toks) - 1:
            self.pos += 1
        return t

    def at(self, val):
        t = self.peek()
        return t.kind == "op" and t.val == val

    def at_id(self, val=None):
        t = self.peek()
        return t.kind == "id" and (val is None or t.val == val)

    def accept(self, val):
        if self.at(val):
            self.next()
            return True
        return False

    def accept_id(self, val):
        if self.at_id(val):
            self.next()
            return True
        return False

    def fail(self, line, code, message):
        self.diags.append(Diag(line, code, message))
        raise Refuse()

    def expect(self, val):
        t = self.peek()
        if not self.accept(val):
            self.fail(t.line, "syntax",
                      "expected %r, got %r" % (val, t.val))

    def expect_id(self):
        t = self.peek()
        if t.kind != "id":
            self.fail(t.line, "syntax",
                      "expected a name, got %r" % (t.val,))
        self.next()
        return t

    def starts_type(self):
        t = self.peek()
        return t.kind == "id" and (t.val in TYPE_WORDS
                                   or t.val in self.typedef_names)

    def parse_specifiers(self):
        """Returns dict: base type string or ('struct',name,fields)
        / ('enum',name,items) / ('typedef',name); flags set."""
        line = self.peek().line
        words = []
        flags = set()
        base = None
        while True:
            t = self.peek()
            if t.kind != "id":
                break
            w = t.val
            if w in ("const", "restrict", "inline", "register"):
                flags.add(w)
                self.next()
            elif w in ("static", "extern", "typedef"):
                flags.add(w)
                self.next()
            elif w == "volatile":
                self.fail(t.line, "unsupported-type",
                          "volatile is not converted")
            elif w == "struct":
                self.next()
                name = None
                if self.peek().kind == "id":
                    name = self.next().val
                fields = None
                if self.accept("{"):
                    fields = []
                    while not self.at("}"):
                        fields.extend(self.parse_field())
                    self.expect("}")
                if name is None and fields is None:
                    self.fail(line, "syntax", "bad struct type")
                base = ("struct", name, fields)
            elif w == "union":
                self.fail(t.line, "unsupported",
                          "union is not converted; use a struct "
                          "or separate variables")
            elif w == "enum":
                self.next()
                name = None
                if self.peek().kind == "id":
                    name = self.next().val
                items = None
                if self.accept("{"):
                    items = []
                    while not self.at("}"):
                        it = self.expect_id()
                        val = None
                        if self.accept("="):
                            val = self.parse_assign()
                        items.append((it.val, val, it.line))
                        if not self.accept(","):
                            break
                    self.expect("}")
                base = ("enum", name, items)
            elif w in TYPE_WORDS or w in self.typedef_names:
                if w in self.typedef_names and (words
                                               or base is not None):
                    break
                if w in self.typedef_names and not words \
                        and base is None:
                    base = ("typedef", w)
                    self.next()
                    break
                words.append(w)
                self.next()
            else:
                break
        if base is None:
            base = self._words_to_type(words, line)
        return {"base": base, "flags": flags, "line": line}

    def _words_to_type(self, words, line):
        if not words:
            self.fail(line, "syntax", "expected a type")
        if "size_t" in words:
            self.fail(line, "unsupported-type",
                      "size_t is unsigned 64-bit and is not "
                      "converted; hold strlen/sizeof results "
                      "in a long")
        unsigned = "unsigned" in words
        core = [w for w in words
                if w not in ("signed", "unsigned")]
        if len(set(words)) != len(words) and \
                words.count("long") != 2:
            self.fail(line, "syntax",
                      "duplicate type specifier in %s"
                      % " ".join(words))
        if unsigned and core not in (
                [], ["char"], ["short"], ["short", "int"],
                ["int"], ["long"], ["long", "int"],
                ["long", "long"], ["long", "long", "int"]):
            self.fail(line, "syntax",
                      "bad type %s" % " ".join(words))
        table = {
            ("void",): "void", ("bool",): "bool",
            ("_Bool",): "bool", ("double",): "double",
            ("char",): "i8u" if unsigned else "i8s",
            ("short",): "i16u" if unsigned else "i16s",
            ("short", "int"): "i16u" if unsigned else "i16s",
            ("int",): "i32u" if unsigned else "i32s",
            (): "i32u" if unsigned else "i32s",
            ("long",): "i64s", ("long", "int"): "i64s",
            ("long", "long"): "i64s",
            ("long", "long", "int"): "i64s",
            ("ssize_t",): "i64s",
            ("ptrdiff_t",): "i64s", ("int64_t",): "i64s",
            ("int32_t",): "i32s", ("int16_t",): "i16s",
            ("int8_t",): "i8s", ("uint32_t",): "i32u",
            ("uint16_t",): "i16u", ("uint8_t",): "i8u",
            ("intptr_t",): "i64s",
        }
        key = tuple(core)
        if key == ("float",):
            self.fail(line, "unsupported-type",
                      "float (32-bit) is not converted; use "
                      "double")
        if key in (("long", "double"), ("uint64_t",),
                   ("uintptr_t",)) or unsigned and \
                core in (["long"], ["long", "long"],
                         ["long", "int"], ["long", "long", "int"]):
            self.fail(line, "unsupported-type",
                      "unsigned 64-bit / long double is not "
                      "converted; Ache int is signed int64")
        if key == ("FILE",):
            return "file"
        if key in table:
            return table[key]
        self.fail(line, "unsupported-type",
                  "type %s is not converted" % " ".join(words))

    def parse_field(self):
        spec = self.parse_specifiers()
        out = []
        while True:
            decl = self.parse_declarator(abstract_ok=False)
            if self.at(":"):
                self.fail(self.peek().line, "unsupported",
                          "bit-fields are not converted")
            out.append((spec, decl))
            if not self.accept(","):
                break
        self.expect(";")
        return out

    def parse_declarator(self, abstract_ok=True):
        """name, pointer count, suffix: ('array', size_expr|None)
        or ('func', params) or None."""
        line = self.peek().line
        ptr = 0
        ptr_const = False
        while self.accept("*"):
            ptr += 1
            while self.at_id("const") or self.at_id("restrict"):
                if self.at_id("const"):
                    ptr_const = True
                self.next()
        name = None
        if self.at("("):
            self.fail(line, "unsupported",
                      "function pointers and parenthesized "
                      "declarators are not converted")
        if self.peek().kind == "id" \
                and self.peek().val not in KEYWORDS:
            name = self.next().val
        elif not abstract_ok:
            self.fail(line, "syntax", "expected a declarator name")
        suffix = None
        if self.accept("["):
            size = None
            if not self.at("]"):
                # static/const inside brackets: skip qualifiers
                while self.peek().kind == "id" and \
                        self.peek().val in ("static", "const",
                                            "restrict"):
                    self.next()
                if not self.at("]"):
                    size = self.parse_assign()
            self.expect("]")
            suffix = ("array", size)
            if self.at("["):
                self.fail(line, "unsupported",
                          "multi-dimensional arrays are not "
                          "converted")
        elif self.at("("):
            suffix = ("func", self.parse_params())
        return {"name": name, "ptr": ptr, "suffix": suffix,
                "ptr_const": ptr_const, "line": line}

    def parse_params(self):
        self.expect("(")
        params = []
        if self.accept(")"):
            return params
        if self.at_id("void") and self.peek(1).val == ")":
            self.next()
            self.next()
            return params
        while True:
            if self.at("..."):
                self.fail(self.peek().line, "unsupported",
                          "variadic functions are not converted")
            spec = self.parse_specifiers()
            decl = self.parse_declarator()
            params.append((spec, decl))
            if self.accept(","):
                continue
            break
        self.expect(")")
        return params

    def parse_initializer(self):
        line = self.peek().line
        if self.accept("{"):
            items = []
            while not self.at("}"):
                designator = None
                if self.accept("."):
                    designator = ("field", self.expect_id().val)
                    self.expect("=")
                elif self.at("["):
                    self.next()
                    idx = self.parse_assign()
                    self.expect("]")
                    self.expect("=")
                    designator = ("index", idx)
                items.append((designator,
                              self.parse_initializer()))
                if not self.accept(","):
                    break
            self.expect("}")
            return node("initlist", line, items=items)
        return self.parse_assign()

    # ----- expressions -----
    def parse_expr(self):
        e = self.parse_assign()
        while self.at(","):
            line = self.next().line
            rhs = self.parse_assign()
            e = node("comma", line, left=e, right=rhs)
        return e

    def parse_assign(self):
        e = self.parse_ternary()
        t = self.peek()
        if t.kind == "op" and t.val in (
                "=", "+=", "-=", "*=", "/=", "%=", "&=", "|=",
                "^=", "<<=", ">>="):
            self.next()
            rhs = self.parse_assign()
            return node("assign", t.line, op=t.val, target=e,
                        value=rhs)
        return e

    def parse_ternary(self):
        e = self.parse_or()
        if self.at("?"):
            line = self.next().line
            then = self.parse_expr()
            self.expect(":")
            els = self.parse_ternary()
            return node("ternary", line, cond=e, then=then,
                        els=els)
        return e

    def _binlevel(self, sub, ops):
        e = sub()
        while True:
            t = self.peek()
            if t.kind == "op" and t.val in ops:
                self.next()
                rhs = sub()
                e = node("bin", t.line, op=t.val, left=e, right=rhs)
            else:
                return e

    def parse_or(self):
        return self._binlevel(self.parse_and, ("||",))

    def parse_and(self):
        return self._binlevel(self.parse_bitor, ("&&",))

    def parse_bitor(self):
        return self._binlevel(self.parse_bitxor, ("|",))

    def parse_bitxor(self):
        return self._binlevel(self.parse_bitand, ("^",))

    def parse_bitand(self):
        return self._binlevel(self.parse_eq, ("&",))

    def parse_eq(self):
        return self._binlevel(self.parse_rel, ("==", "!="))

    def parse_rel(self):
        return self._binlevel(self.parse_shift,
                              ("<", ">", "<=", ">="))

    def parse_shift(self):
        return self._binlevel(self.parse_add, ("<<", ">>"))

    def parse_add(self):
        return self._binlevel(self.parse_mul, ("+", "-"))

    def parse_mul(self):
        return self._binlevel(self.parse_cast,
                              ("*", "/", "%"))

    def parse_cast(self):
        if self.at("(") and self._looks_like_cast():
            line = self.next().line
            spec = self.parse_specifiers()
            decl = self.parse_declarator()
            self.expect(")")
            if self.at("{"):
                self.fail(line, "unsupported",
                          "compound literals are not converted")
            operand = self.parse_cast()
            return node("cast", line, spec=spec, decl=decl,
                        operand=operand)
        return self.parse_unary()

    def _looks_like_cast(self):
        # '(' then a type word / typedef name, and the token after
        # the type-ish run is ')' or '*'
        t = self.peek(1)
        if t.kind != "id":
            return False
        if t.val not in TYPE_WORDS \
                and t.val not in self.typedef_names:
            return False
        i = self.pos + 1
        if self.toks[i].val in ("struct", "enum", "union"):
            i += 1
            if i < len(self.toks) \
                    and self.toks[i].kind == "id":
                i += 1
            if i < len(self.toks) and self.toks[i].val == "{":
                depth = 0
                while i < len(self.toks):
                    if self.toks[i].val == "{":
                        depth += 1
                    elif self.toks[i].val == "}":
                        depth -= 1
                        if depth == 0:
                            i += 1
                            break
                    i += 1
        while i < len(self.toks) and self.toks[i].kind == "id" \
                and (self.toks[i].val in TYPE_WORDS
                     or self.toks[i].val in self.typedef_names):
            i += 1
        while i < len(self.toks) and self.toks[i].val == "*":
            i += 1
        return i < len(self.toks) and self.toks[i].val == ")"

    def parse_unary(self):
        t = self.peek()
        if t.kind == "op" and t.val in ("++", "--", "+", "-",
                                        "!", "~", "*", "&"):
            self.next()
            operand = self.parse_cast()
            return node("unary", t.line, op=t.val, operand=operand)
        if self.at_id("sizeof"):
            line = self.next().line
            if self.at("(") and self._looks_like_cast():
                self.next()
                spec = self.parse_specifiers()
                decl = self.parse_declarator()
                self.expect(")")
                return node("sizeof_type", line, spec=spec,
                            decl=decl)
            operand = self.parse_unary()
            return node("sizeof_expr", line, operand=operand)
        return self.parse_postfix()

    def parse_postfix(self):
        e = self.parse_primary()
        while True:
            t = self.peek()
            if self.accept("["):
                idx = self.parse_expr()
                self.expect("]")
                e = node("index", t.line, base=e, index=idx)
            elif self.accept("("):
                args = []
                if not self.at(")"):
                    while True:
                        args.append(self.parse_assign())
                        if not self.accept(","):
                            break
                self.expect(")")
                e = node("call", t.line, func=e, args=args)
            elif self.accept("."):
                field = self.expect_id()
                e = node("field", t.line, base=e, name=field.val)
            elif self.accept("->"):
                field = self.expect_id()
                e = node("arrow", t.line, base=e, name=field.val)
            elif t.kind == "op" and t.val in ("++", "--"):
                self.next()
                e = node("postfix", t.line, op=t.val, operand=e)
            else:
                return e

    def parse_primary(self):
        t = self.next()
        if t.kind == "int":
            return node("intlit", t.line, text=t.val[0],
                        suffix=t.val[1])
        if t.kind == "float":
            return node("floatlit", t.line, text=t.val[0],
                        suffix=t.val[1])
        if t.kind == "str":
            text = t.val
            while self.peek().kind == "str":
                text += self.next().val
            if "\0" in text:
                self.fail(t.line, "string-nul",
                          "string literal contains a NUL byte")
            return node("strlit", t.line, text=text)
        if t.kind == "char":
            return node("charlit", t.line, value=t.val)
        if t.kind == "id":
            return node("ident", t.line, name=t.val)
        if t.kind == "op" and t.val == "(":
            e = self.parse_expr()
            self.expect(")")
            return e
        self.fail(t.line, "syntax",
                  "unexpected %r in expression" % (t.val,))

    # ----- statements -----
    def parse_block(self):
        line = self.peek().line
        self.expect("{")
        stmts = []
        while not self.at("}"):
            if self.peek().kind == "eof":
                self.fail(line, "syntax", "unterminated block")
            stmts.append(self.parse_stmt())
        self.expect("}")
        return node("block", line, stmts=stmts)

    def parse_decl_stmt(self):
        spec = self.parse_specifiers()
        decls = []
        if self.accept(";"):
            return node("decl", spec["line"], spec=spec, decls=[])
        while True:
            decl = self.parse_declarator(abstract_ok=False)
            init = None
            if self.accept("="):
                init = self.parse_initializer()
            decls.append((decl, init))
            if not self.accept(","):
                break
        self.expect(";")
        return node("decl", spec["line"], spec=spec, decls=decls)

    def parse_stmt(self):
        t = self.peek()
        if self.at("{"):
            return self.parse_block()
        if self.accept(";"):
            return node("empty", t.line)
        if t.kind == "id":
            w = t.val
            if w == "if":
                self.next()
                self.expect("(")
                cond = self.parse_expr()
                self.expect(")")
                then = self.parse_stmt()
                els = None
                if self.accept_id("else"):
                    els = self.parse_stmt()
                return node("if", t.line, cond=cond, then=then,
                            els=els)
            if w == "while":
                self.next()
                self.expect("(")
                cond = self.parse_expr()
                self.expect(")")
                body = self.parse_stmt()
                return node("while", t.line, cond=cond, body=body)
            if w == "do":
                self.next()
                body = self.parse_stmt()
                if not self.accept_id("while"):
                    self.fail(t.line, "syntax",
                              "expected while after do body")
                self.expect("(")
                cond = self.parse_expr()
                self.expect(")")
                self.expect(";")
                return node("dowhile", t.line, cond=cond, body=body)
            if w == "for":
                self.next()
                self.expect("(")
                init = None
                if self.starts_type():
                    init = self.parse_decl_stmt()
                elif not self.accept(";"):
                    init = node("exprstmt", t.line,
                                expr=self.parse_expr())
                    self.expect(";")
                cond = None
                if not self.at(";"):
                    cond = self.parse_expr()
                self.expect(";")
                inc = None
                if not self.at(")"):
                    inc = self.parse_expr()
                self.expect(")")
                body = self.parse_stmt()
                return node("for", t.line, init=init, cond=cond,
                            inc=inc, body=body)
            if w == "switch":
                self.next()
                self.expect("(")
                expr = self.parse_expr()
                self.expect(")")
                self.expect("{")
                groups = []
                while not self.at("}"):
                    labels = []
                    while True:
                        if self.accept_id("case"):
                            labels.append(
                                ("case", self.parse_ternary()))
                            self.expect(":")
                        elif self.accept_id("default"):
                            labels.append(("default", None))
                            self.expect(":")
                        else:
                            break
                    if not labels:
                        self.fail(self.peek().line, "syntax",
                                  "expected case/default in "
                                  "switch")
                    stmts = []
                    while not self.at("}") \
                            and not self.at_id("case") \
                            and not self.at_id("default"):
                        stmts.append(self.parse_stmt())
                    groups.append((labels, stmts))
                self.expect("}")
                return node("switch", t.line, expr=expr,
                            groups=groups)
            if w in ("break", "continue"):
                self.next()
                self.expect(";")
                return node(w, t.line)
            if w == "return":
                self.next()
                expr = None
                if not self.at(";"):
                    expr = self.parse_expr()
                self.expect(";")
                return node("return", t.line, expr=expr)
            if w == "goto":
                self.fail(t.line, "unsupported",
                          "goto is not converted; structure the "
                          "control flow")
            if self.starts_type():
                return self.parse_decl_stmt()
        expr = self.parse_expr()
        self.expect(";")
        return node("exprstmt", t.line, expr=expr)


HELPERS = {
    "c_write": [
        "fn c_write(s: string) -> int {",
        "    let ok = append_file(\"/dev/stdout\", s)",
        "    if ok { return len(s) }",
        "    return -1",
        "}",
        "",
    ],
    "c_ewrite": [
        "fn c_ewrite(s: string) -> int {",
        "    let ok = append_file(\"/dev/stderr\", s)",
        "    if ok { return len(s) }",
        "    return -1",
        "}",
        "",
    ],
    "c_bool": [
        "fn c_bool(x: int) -> int {",
        "    if x != 0 { return 1 }",
        "    return 0",
        "}",
        "fn c_b2i(b: bool) -> int {",
        "    if b { return 1 }",
        "    return 0",
        "}",
        "",
    ],
    "c_norm": [
        "fn c_s8(x: int) -> int {",
        "    let y = x & 255",
        "    if y >= 128 { return y - 256 }",
        "    return y",
        "}",
        "fn c_s16(x: int) -> int {",
        "    let y = x & 65535",
        "    if y >= 32768 { return y - 65536 }",
        "    return y",
        "}",
        "fn c_s32(x: int) -> int {",
        "    let y = x & 4294967295",
        "    if y >= 2147483648 { return y - 4294967296 }",
        "    return y",
        "}",
        "fn c_u8(x: int) -> int { return x & 255 }",
        "fn c_u16(x: int) -> int { return x & 65535 }",
        "fn c_u32(x: int) -> int { return x & 4294967295 }",
        "",
    ],
    "c_div": [
        "fn c_div(a: int, b: int) -> int {",
        "    if b == 0 {",
        "        eprint(\"c: integer division by zero\")",
        "        exit(1)",
        "    }",
        "    if a == -9223372036854775807 - 1 && b == -1 {",
        "        eprint(\"c: integer division overflow\")",
        "        exit(1)",
        "    }",
        "    return a / b",
        "}",
        "fn c_rem(a: int, b: int) -> int {",
        "    if b == 0 {",
        "        eprint(\"c: integer division by zero\")",
        "        exit(1)",
        "    }",
        "    if a == -9223372036854775807 - 1 && b == -1 {",
        "        return 0",
        "    }",
        "    return a % b",
        "}",
        "fn c_div32(a: int, b: int) -> int {",
        "    if b == 0 {",
        "        eprint(\"c: integer division by zero\")",
        "        exit(1)",
        "    }",
        "    if a == -2147483648 && b == -1 {",
        "        eprint(\"c: integer division overflow\")",
        "        exit(1)",
        "    }",
        "    return a / b",
        "}",
        "",
    ],
    "c_shift": [
        "fn c_shl(a: int, n: int, width: int) -> int {",
        "    if n < 0 || n >= width {",
        "        eprint(\"c: shift count out of range\")",
        "        exit(1)",
        "    }",
        "    return a << n",
        "}",
        "fn c_shr(a: int, n: int, width: int) -> int {",
        "    if n < 0 || n >= width {",
        "        eprint(\"c: shift count out of range\")",
        "        exit(1)",
        "    }",
        "    return a >> n",
        "}",
        "",
    ],
    # Exact float -> int (C truncation toward zero). The
    # bounds are exact powers of two (lo inclusive, hi
    # exclusive); a value whose truncation lands in range
    # converts, anything else (NaN included) traps, since
    # the C conversion is UB there. Decimal digit
    # extraction would round above 2^53, so decompose the
    # floored magnitude in powers of two instead: every
    # step is exact. lo - 1.0 rounds back to lo when lo is
    # -2^63, so the low check also requires x < lo, which
    # keeps -2^63 itself (INT64_MIN) in range.
    "c_f2i": [
        "fn c_f2i(x: float, lo: float, hi: float) -> int {",
        "    if is_nan(x) || x >= hi || "
        "(x < lo && x <= lo - 1.0) {",
        "        eprint(\"c: float to int conversion out of \" +"
        " \"range\")",
        "        exit(1)",
        "    }",
        "    if x == 0.0 - 9223372036854775808.0 {",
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
    "c_byte": [
        "fn c_byte(s: string, i: int) -> int {",
        "    if i == len(s) { return 0 }",
        "    let b = byte_at(s, i)",
        "    if b >= 128 { return b - 256 }",
        "    return b",
        "}",
        "fn c_ubyte(s: string, i: int) -> int {",
        "    if i == len(s) { return 0 }",
        "    return byte_at(s, i)",
        "}",
        # Capacity-aware read, emitted only where the bytes
        # past the terminating NUL are provably the zero fill
        # of the initializer: within capacity they read 0.
        "fn c_byte_cap(s: string, i: int, cap: int) -> int {",
        "    if i < 0 || i >= cap {",
        "        eprint(\"c: char buffer index out of range\")",
        "        exit(1)",
        "    }",
        "    if i >= len(s) { return 0 }",
        "    let b = byte_at(s, i)",
        "    if b >= 128 { return b - 256 }",
        "    return b",
        "}",
        "",
    ],
    "c_setbyte": [
        "fn c_setbyte(s: string, i: int, v: int, cap: int)"
        " -> string {",
        "    if i < 0 || (cap > 0 && i >= cap) {",
        "        eprint(\"c: char buffer index out of range\")",
        "        exit(1)",
        "    }",
        "    let b = v & 255",
        "    if i > len(s) {",
        # Writing zero past the NUL changes nothing the
        # string representation carries; a nonzero byte
        # there has nowhere to live (Ache strings cannot
        # hold the NUL before it), so refuse at runtime
        # when conversion could not prove it statically.
        "        if b == 0 { return s }",
        "        eprint(\"c: write past the terminating NUL is"
        " not converted\")",
        "        exit(1)",
        "    }",
        "    if b == 0 { return slice(s, 0, i) }",
        "    if i == len(s) { return s + chr(b) }",
        "    return slice(s, 0, i) + chr(b)"
        " + slice(s, i + 1, len(s))",
        "}",
        "fn c_checkcap(s: string, cap: int) -> string {",
        "    if cap > 0 && len(s) >= cap {",
        "        eprint(\"c: char buffer overflow\")",
        "        exit(1)",
        "    }",
        "    return s",
        "}",
        "fn c_strfrom(s: string, i: int) -> string {",
        "    if i < 0 { return \"\" }",
        "    return slice(s, i, len(s))",
        "}",
        "",
    ],
    "c_strcmp": [
        "fn c_strcmp(a: string, b: string) -> int {",
        "    let mut i = 0",
        "    while true {",
        "        let mut ca = 0",
        "        let mut cb = 0",
        "        if i < len(a) { ca = byte_at(a, i) }",
        "        if i < len(b) { cb = byte_at(b, i) }",
        "        if ca != cb { return ca - cb }",
        "        if ca == 0 { return 0 }",
        "        i += 1",
        "    }",
        "    return 0",
        "}",
        "",
    ],
    "c_atoi": [
        "fn c_atoi(s: string) -> int {",
        "    let mut i = 0",
        "    while i < len(s) && is_space(byte_at(s, i)) {",
        "        i += 1",
        "    }",
        "    let mut neg = false",
        "    if i < len(s) && byte_at(s, i) == 45 {",
        "        neg = true",
        "        i += 1",
        "    } else if i < len(s) && byte_at(s, i) == 43 {",
        "        i += 1",
        "    }",
        "    let mut v = 0",
        "    while i < len(s) && is_digit(byte_at(s, i)) {",
        "        v = v * 10 + byte_at(s, i) - 48",
        "        i += 1",
        "    }",
        "    if neg { return 0 - v }",
        "    return v",
        "}",
        "",
    ],
    "c_atof": [
        "fn c_atof(s: string) -> float {",
        "    let mut i = 0",
        "    while i < len(s) && is_space(byte_at(s, i)) {",
        "        i += 1",
        "    }",
        "    let start = i",
        "    if i < len(s) && (byte_at(s, i) == 45 || "
        "byte_at(s, i) == 43) { i += 1 }",
        "    let rest = lower(slice(s, i, len(s)))",
        "    if starts_with(rest, \"inf\") {",
        "        if start < len(s) && byte_at(s, start) == 45 {",
        "            return 0.0 - parse_float(\"inf\")",
        "        }",
        "        return parse_float(\"inf\")",
        "    }",
        "    if starts_with(rest, \"nan\") {",
        "        return parse_float(\"nan\")",
        "    }",
        "    let mut digits = 0",
        "    while i < len(s) && is_digit(byte_at(s, i)) {",
        "        i += 1",
        "        digits += 1",
        "    }",
        "    if i < len(s) && byte_at(s, i) == 46 {",
        "        i += 1",
        "        while i < len(s) && is_digit(byte_at(s, i)) {",
        "            i += 1",
        "            digits += 1",
        "        }",
        "    }",
        "    if digits == 0 { return 0.0 }",
        "    if i < len(s) && (byte_at(s, i) == 101 || "
        "byte_at(s, i) == 69) {",
        "        let mut j = i + 1",
        "        if j < len(s) && (byte_at(s, j) == 45 || "
        "byte_at(s, j) == 43) { j += 1 }",
        "        let exp_start = j",
        "        while j < len(s) && is_digit(byte_at(s, j)) {",
        "            j += 1",
        "        }",
        "        if j > exp_start { i = j }",
        "    }",
        "    let v = parse_float(slice(s, start, i))",
        "    if is_nan(v) { return 0.0 }",
        "    return v",
        "}",
        "",
    ],
    "c_pad": [
        "fn c_pad(sign: string, body: string, width: int, "
        "flags: int, zero_ok: bool) -> string {",
        "    let mut out = sign + body",
        "    if len(out) >= width { return out }",
        "    let padn = width - len(out)",
        "    if (flags & 1) != 0 {",
        "        return out + repeat(\" \", padn)",
        "    }",
        "    if zero_ok && (flags & 8) != 0 {",
        "        return sign + repeat(\"0\", padn) + body",
        "    }",
        "    return repeat(\" \", padn) + out",
        "}",
        "",
    ],
    "c_fmt_int": [
        "fn c_fmt_int(v: int, width: int, prec: int, "
        "flags: int) -> string {",
        "    let mut sign = \"\"",
        "    let mut digits = str(v)",
        "    if v < 0 {",
        "        sign = \"-\"",
        "        digits = slice(digits, 1, len(digits))",
        "    } else if (flags & 2) != 0 {",
        "        sign = \"+\"",
        "    } else if (flags & 4) != 0 {",
        "        sign = \" \"",
        "    }",
        "    if v == 0 && prec == 0 { digits = \"\" }",
        "    if prec > len(digits) {",
        "        digits = repeat(\"0\", prec - len(digits)) + digits",
        "    }",
        "    let zero_ok = prec < 0",
        "    return c_pad(sign, digits, width, flags, zero_ok)",
        "}",
        "fn c_fmt_uint(v: int, width: int, prec: int, "
        "flags: int, base: int, up: bool) -> string {",
        "    let mut digits = \"\"",
        "    let mut hi = (v >> 32) & 4294967295",
        "    let mut lo = v & 4294967295",
        "    if v == 0 { digits = \"0\" }",
        "    while hi > 0 || lo > 0 {",
        "        let cur = (hi % base) * 4294967296 + lo",
        "        let d = cur % base",
        "        lo = cur / base",
        "        hi = hi / base",
        "        let mut ch = \"\"",
        "        if d < 10 { ch = chr(48 + d) }",
        "        if d >= 10 && up { ch = chr(55 + d) }",
        "        if d >= 10 && !up { ch = chr(87 + d) }",
        "        digits = ch + digits",
        "    }",
        "    let mut prefix = \"\"",
        "    if (flags & 16) != 0 && base == 16 && v != 0 {",
        "        if up { prefix = \"0X\" }",
        "        if !up { prefix = \"0x\" }",
        "    }",
        "    if v == 0 && prec == 0 { digits = \"\" }",
        "    if (flags & 16) != 0 && base == 8 {",
        "        if digits == \"\" { digits = \"0\" }",
        "        if !starts_with(digits, \"0\") {",
        "            digits = \"0\" + digits",
        "        }",
        "    }",
        "    if prec > len(digits) {",
        "        digits = repeat(\"0\", prec - len(digits)) + digits",
        "    }",
        "    let zero_ok = prec < 0",
        "    return c_pad(prefix, digits, width, flags, zero_ok)",
        "}",
        "",
    ],
    "c_fmt_str": [
        "fn c_fmt_str(s: string, width: int, prec: int, "
        "flags: int) -> string {",
        "    let mut body = s",
        "    if prec >= 0 && prec < len(body) {",
        "        body = slice(body, 0, prec)",
        "    }",
        "    return c_pad(\"\", body, width, flags & 1, false)",
        "}",
        "fn c_fmt_chr(v: int, width: int, flags: int) -> string {",
        "    return c_pad(\"\", chr(v & 255), width, flags & 1, "
        "false)",
        "}",
        "",
    ],
}

# Exact printf float formatting. c_digits returns
# "neg|digits|pointpos": value = digits with the decimal point
# after pointpos digits (pointpos may be <= 0 or > len).
# Digits are the exact decimal expansion of the binary value.
_C_FLOAT = [
    "fn c_digits(x: float) -> string {",
    "    let mut neg = 0",
    "    let mut v = x",
    "    if x < 0.0 || (x == 0.0 && 1.0 / x < 0.0) {",
    "        neg = 1",
    "        v = 0.0 - x",
    "    }",
    "    if v == 0.0 { return str(neg) + \"|0|1\" }",
    "    let mut m = v",
    "    let mut e = 0",
    "    while m >= 9007199254740992.0 {",
    "        m = m / 2.0",
    "        e += 1",
    "    }",
    "    while m < 4503599627370496.0 {",
    "        m = m * 2.0",
    "        e -= 1",
    "    }",
    "    let mut digs = [0]",
    "    truncate(digs, 0)",
    "    let mut mm = m",
    "    while mm >= 1.0 {",
    "        let q = floor(mm / 10.0)",
    "        let mut r = mm - q * 10.0",
    "        if r >= 10.0 { r = r - 10.0 }",
    "        if r < 0.0 { r = r + 10.0 }",
    "        let mut di = 0",
    "        while di * 1.0 < r { di += 1 }",
    "        push(digs, di)",
    "        mm = floor((mm - r) / 10.0)",
    "    }",
    "    let mut mult = 2",
    "    let mut times = e",
    "    if e < 0 {",
    "        mult = 5",
    "        times = 0 - e",
    "    }",
    "    let mut k = 0",
    "    while k < times {",
    "        let mut carry = 0",
    "        let mut i = 0",
    "        while i < len(digs) {",
    "            let vv = digs[i] * mult + carry",
    "            digs[i] = vv % 10",
    "            carry = vv / 10",
    "            i += 1",
    "        }",
    "        while carry > 0 {",
    "            push(digs, carry % 10)",
    "            carry = carry / 10",
    "        }",
    "        k += 1",
    "    }",
    "    let mut digits = \"\"",
    "    let mut i = len(digs) - 1",
    "    while i >= 0 {",
    "        digits = digits + chr(48 + digs[i])",
    "        i -= 1",
    "    }",
    "    let mut pointpos = len(digits)",
    "    if e < 0 { pointpos = len(digits) + e }",
    "    return str(neg) + \"|\" + digits + \"|\" + str(pointpos)",
    "}",
    "fn c_round_sig(digits: string, pointpos: int, keep: int)"
    " -> string {",
    "    if keep < 0 { return \"0|1\" }",
    "    if keep == 0 {",
    "        let first = byte_at(digits, 0) - 48",
    "        let mut rest = false",
    "        let mut i = 1",
    "        while i < len(digits) {",
    "            if byte_at(digits, i) != 48 { rest = true }",
    "            i += 1",
    "        }",
    "        if first > 5 || (first == 5 && rest) {",
    "            return \"1|\" + str(pointpos + 1)",
    "        }",
    "        return \"0|1\"",
    "    }",
    "    if len(digits) <= keep {",
    "        return digits + repeat(\"0\", keep - len(digits))"
    " + \"|\" + str(pointpos)",
    "    }",
    "    let mut kept = slice(digits, 0, keep)",
    "    let dropped = byte_at(digits, keep) - 48",
    "    let mut rest = false",
    "    let mut i = keep + 1",
    "    while i < len(digits) {",
    "        if byte_at(digits, i) != 48 { rest = true }",
    "        i += 1",
    "    }",
    "    let last = byte_at(kept, keep - 1) - 48",
    "    let mut up = false",
    "    if dropped > 5 { up = true }",
    "    if dropped == 5 && rest { up = true }",
    "    if dropped == 5 && !rest && last % 2 == 1 { up = true }",
    "    if !up { return kept + \"|\" + str(pointpos) }",
    "    let mut j = keep - 1",
    "    let mut carry = 1",
    "    let mut out = \"\"",
    "    while j >= 0 {",
    "        let d = byte_at(kept, j) - 48 + carry",
    "        if d == 10 {",
    "            out = \"0\" + out",
    "            carry = 1",
    "        } else {",
    "            out = chr(48 + d) + out",
    "            carry = 0",
    "        }",
    "        j -= 1",
    "    }",
    "    if carry == 1 {",
    "        return \"1\" + repeat(\"0\", keep - 1) + \"|\""
    " + str(pointpos + 1)",
    "    }",
    "    return out + \"|\" + str(pointpos)",
    "}",
    "fn c_strip_frac(s: string) -> string {",
    "    let mut out = s",
    "    if contains(out, \".\") {",
    "        while ends_with(out, \"0\") {",
    "            out = slice(out, 0, len(out) - 1)",
    "        }",
    "        if ends_with(out, \".\") {",
    "            out = slice(out, 0, len(out) - 1)",
    "        }",
    "    }",
    "    return out",
    "}",
    "fn c_fixed_body(digits: string, pointpos: int, prec: int,"
    " alt: bool) -> string {",
    "    let mut intpart = \"0\"",
    "    let mut frac = \"\"",
    "    if pointpos > 0 {",
    "        if pointpos >= len(digits) {",
    "            intpart = digits + repeat(\"0\","
    " pointpos - len(digits))",
    "        } else {",
    "            intpart = slice(digits, 0, pointpos)",
    "            frac = slice(digits, pointpos, len(digits))",
    "        }",
    "    } else {",
    "        frac = repeat(\"0\", 0 - pointpos) + digits",
    "    }",
    "    if len(frac) < prec {",
    "        frac = frac + repeat(\"0\", prec - len(frac))",
    "    }",
    "    if len(frac) > prec { frac = slice(frac, 0, prec) }",
    "    if prec == 0 {",
    "        if alt { return intpart + \".\" }",
    "        return intpart",
    "    }",
    "    return intpart + \".\" + frac",
    "}",
    "fn c_sci_body(digits: string, pointpos: int, prec: int,"
    " alt: bool, up: bool) -> string {",
    "    let exp = pointpos - 1",
    "    let mut mant = slice(digits, 0, 1)",
    "    let mut frac = \"\"",
    "    if len(digits) > 1 {",
    "        frac = slice(digits, 1, len(digits))",
    "    }",
    "    if len(frac) < prec {",
    "        frac = frac + repeat(\"0\", prec - len(frac))",
    "    }",
    "    if len(frac) > prec { frac = slice(frac, 0, prec) }",
    "    if prec > 0 { mant = mant + \".\" + frac }",
    "    if prec == 0 && alt { mant = mant + \".\" }",
    "    let mut esign = \"+\"",
    "    let mut eabs = exp",
    "    if exp < 0 {",
    "        esign = \"-\"",
    "        eabs = 0 - exp",
    "    }",
    "    let mut estr = str(eabs)",
    "    if len(estr) < 2 { estr = \"0\" + estr }",
    "    let mut echar = \"e\"",
    "    if up { echar = \"E\" }",
    "    return mant + echar + esign + estr",
    "}",
    "fn c_fmt_float(x: float, prec: int, width: int,"
    " flags: int, mode: int, up: bool) -> string {",
    "    let alt = (flags & 16) != 0",
    "    if is_nan(x) || is_inf(x) {",
    "        let mut body = \"nan\"",
    "        if is_inf(x) { body = \"inf\" }",
    "        if up { body = upper(body) }",
    "        let mut sign = \"\"",
    "        if x < 0.0 { sign = \"-\" }",
    "        if sign == \"\" && (flags & 2) != 0 { sign = \"+\" }",
    "        if sign == \"\" && (flags & 4) != 0 { sign = \" \" }",
    "        return c_pad(sign, body, width, flags, false)",
    "    }",
    "    let parts = split(c_digits(x), \"|\")",
    "    let neg = parts[0] == \"1\"",
    "    let mut digits = parts[1]",
    "    let mut pointpos = parse_int(parts[2])",
    "    let mut body = \"\"",
    "    if mode == 0 {",
    "        let r = split(c_round_sig(digits, pointpos,"
    " pointpos + prec), \"|\")",
    "        digits = r[0]",
    "        pointpos = parse_int(r[1])",
    "        body = c_fixed_body(digits, pointpos, prec, alt)",
    "    }",
    "    if mode == 1 {",
    "        let r = split(c_round_sig(digits, pointpos,"
    " prec + 1), \"|\")",
    "        digits = r[0]",
    "        pointpos = parse_int(r[1])",
    "        body = c_sci_body(digits, pointpos, prec, alt,"
    " up)",
    "    }",
    "    if mode == 2 {",
    "        let mut p = prec",
    "        if p == 0 { p = 1 }",
    "        let r = split(c_round_sig(digits, pointpos, p),"
    " \"|\")",
    "        digits = r[0]",
    "        pointpos = parse_int(r[1])",
    "        let exp = pointpos - 1",
    "        if digits == \"0\" {",
    "            body = \"0\"",
    "            if alt {",
    "                body = \"0.\" + repeat(\"0\", p - 1)",
    "            }",
    "        } else if exp < -4 || exp >= p {",
    "            body = c_sci_body(digits, pointpos, p - 1,"
    " alt, up)",
    "            if !alt {",
    "                let mut epos = index_of(body, \"e\")",
    "                if epos < 0 { epos = index_of(body, \"E\") }",
    "                body = c_strip_frac(slice(body, 0, epos))"
    " + slice(body, epos, len(body))",
    "            }",
    "        } else {",
    "            body = c_fixed_body(digits, pointpos,"
    " p - 1 - exp, alt)",
    "            if !alt { body = c_strip_frac(body) }",
    "        }",
    "    }",
    "    let mut sign = \"\"",
    "    if neg { sign = \"-\" }",
    "    if sign == \"\" && (flags & 2) != 0 { sign = \"+\" }",
    "    if sign == \"\" && (flags & 4) != 0 { sign = \" \" }",
    "    return c_pad(sign, body, width, flags, true)",
    "}",
    "",
]
HELPERS["c_fmt_float"] = _C_FLOAT


def ache_type(ty):
    if ty in INT_TYPES or ty == "bool":
        return "int"
    if ty == "double":
        return "float"
    if ty == "string" or ty.startswith("charbuf"):
        return "string"
    if ty.startswith("struct:"):
        return ty.split(":", 1)[1]
    if ty.startswith("array:"):
        return "[int]"
    if ty.startswith("strarray:"):
        return "[string]"
    return None


def zero_code(ty):
    if ty in INT_TYPES or ty == "bool":
        return "0"
    if ty == "double":
        return "0.0"
    if ty == "string" or ty.startswith("charbuf"):
        return '""'
    return None


def bits_of(ty):
    if ty in ("i8s", "i8u", "bool"):
        return 8
    if ty in ("i16s", "i16u"):
        return 16
    if ty in ("i32s", "i32u"):
        return 32
    return 64


def is_unsigned(ty):
    return ty.endswith("u")


class Converter:
    def __init__(self, source, name="library"):
        self.source = source
        self.name = name
        self.diags = []
        self.helpers = set()
        self.structs = {}      # c name -> {ache, fields:[(c,ache,ty)]}
        self.typedefs = {}     # name -> ty
        self.enum_consts = {}  # name -> int value
        self.funcs = {}        # c name -> {ache, params, ret, body}
        self.globals = {}      # c name -> (ty, ache, const)
        self.items = []        # (kind, payload) in source order
        self.out = []
        self.pending = []      # hoisted lines (indent, text)
        self.scopes = []
        self.ctx = []          # break/continue contexts
        self.tmp = 0
        self.cur_ret = "void"
        self.cur_func = ""
        self.cur_params = set()
        self.has_main = False
        self.static_locals = []
        # Ache name allocation: C namespaces (struct tag vs
        # ordinary identifier, field vs variable) collapse in
        # Ache, and reserved-name mangling (len -> len_v) can
        # collide with a real len_v. Allocate every emitted
        # name through ache_name so distinct C names that share
        # an Ache namespace never share an Ache name.
        self._names = {}       # (kind, scope, c name) -> ache
        self._used_names = {
            "main", "c_write", "c_ewrite", "c_bool", "c_b2i",
            "c_s8", "c_s16", "c_s32", "c_u8", "c_u16", "c_u32",
            "c_div", "c_rem", "c_div32", "c_shl", "c_shr",
            "c_f2i", "c_byte", "c_ubyte", "c_byte_cap",
            "c_setbyte",
            "c_checkcap", "c_strfrom", "c_strcmp", "c_atoi",
            "c_atof", "c_pad", "c_fmt_int", "c_fmt_uint",
            "c_fmt_str", "c_fmt_chr", "c_digits", "c_round_sig",
            "c_strip_frac", "c_fixed_body", "c_sci_body",
            "c_fmt_float",
        }
        self._used_fields = {}  # struct c name -> set of ache
        # Hoist guard: while >0, emitting a hoisted statement
        # would escape a conditional/repeated context (right of
        # &&/||, ternary branch, loop condition, constant
        # initializer) and run at the wrong time. Refuse instead.
        self.no_hoist = 0
        self.no_hoist_ctx = []  # (line, message)
        # Alias tracking: (buffer identity, seq, line, func,
        # in_loop) for escapes and mutations of char buffers.
        self.alias_escapes = []
        self.buffer_mutations = []
        self.event_seq = 0
        self.loop_depth = 0
        # Char-buffer tail state by Ache name:
        # [known strlen or None, bytes past the NUL are
        # provably the initializer's zero fill]. Ache
        # strings cannot hold a NUL, so trailing buffer
        # bytes exist only as this proof; anything that
        # could change them invalidates it.
        self._buf_state = {}
        self._mutated_buf_aches = set()
        self._enum_defs = set()   # id(items) already seen
        self._enum_tags = set()
        self._struct_defs = set()  # id(fields) already seen

    def diag(self, line, code, message):
        self.diags.append(Diag(line, code, message))
        raise Refuse()

    def fresh(self, prefix="c_t"):
        self.tmp += 1
        return "%s%d" % (prefix, self.tmp)

    def helper(self, h):
        self.helpers.add(h)
        deps = {"c_fmt_int": ["c_pad"], "c_fmt_str": ["c_pad"],
                "c_fmt_float": ["c_pad"], "c_div": [],
                "c_byte": []}
        for d in deps.get(h, []):
            self.helpers.add(d)

    def ache_name(self, name, kind="value", scope=None):
        if kind == "function" and name == "main":
            return "main"
        key = (kind, scope, name)
        if key in self._names:
            return self._names[key]
        if kind == "static":
            base = "%s_%s" % (scope, name)
        else:
            base = name
        if base in RESERVED or base.startswith("c_"):
            base = base + "_v"
        if kind == "field":
            used = self._used_fields.setdefault(scope, set())
        else:
            used = self._used_names
        cand = base
        n = 2
        while cand in used:
            cand = "%s_%d" % (base, n)
            n += 1
        used.add(cand)
        self._names[key] = cand
        return cand

    def _local_name(self, name):
        """A fresh Ache name for one local declaration.

        Bare blocks and for-init declarations are emitted flat
        (no Ache braces), so reusing the outer binding's name
        would overwrite it and leak past the C scope. Every
        declaration therefore gets its own name, distinct from
        globals, parameters, functions, types, and every other
        local; scope lookup decides which one a use means."""
        base = name
        if base in RESERVED or base.startswith("c_"):
            base = base + "_v"
        cand = base
        n = 2
        while cand in self._used_names:
            cand = "%s_%d" % (base, n)
            n += 1
        self._used_names.add(cand)
        return cand

    def _guard_hoist(self):
        if self.no_hoist:
            line, message = self.no_hoist_ctx[-1]
            self.diag(line, "unsupported", message)

    def _conditional(self, line, message):
        """Context manager-ish pair: returns a restore callable
        is awkward in this codebase, so callers use
        _enter_conditional/_leave_conditional."""
        self.no_hoist += 1
        self.no_hoist_ctx.append((line, message))

    def _leave_conditional(self):
        self.no_hoist -= 1
        self.no_hoist_ctx.pop()

    # ----- char-buffer alias tracking -----
    # A char * alias of a char buffer is an Ache string
    # snapshot. If the buffer is mutated after the alias is
    # taken (or in another function / another loop iteration),
    # the snapshot silently goes stale, so refuse. Direct
    # reads (printf, strlen, strcmp, an immediately-consumed
    # strchr result) are not escapes and stay allowed.
    def _buffer_identities(self, node):
        if not isinstance(node, dict):
            return set()
        k = node["kind"]
        if k == "ident":
            found = self.lookup(node["name"])
            if found is not None and found[0].startswith(
                    "charbuf"):
                if any(node["name"] in sc
                       for sc in self.scopes):
                    if any(nm == node["name"]
                           for nm, _t, _a, _c, _l
                           in self.static_locals):
                        return {("static", self.cur_func,
                                 node["name"])}
                    return {("local", self.cur_func,
                             node["name"])}
                return {("global", node["name"])}
            return set()
        if k == "field" and node["base"]["kind"] == "ident":
            found = self.lookup(node["base"]["name"])
            if found is not None and found[0].startswith(
                    "struct:"):
                entry = self.struct_entry(found[0])
                for cname, _a, fty in entry["fields"]:
                    if cname == node["name"] and \
                            fty.startswith("charbuf"):
                        bname = node["base"]["name"]
                        if any(bname in sc
                               for sc in self.scopes):
                            return {("local", self.cur_func,
                                     bname + "." + cname)}
                        return {("global",
                                 bname + "." + cname)}
            return set()
        if k == "bin" and node["op"] == "+":
            return self._buffer_identities(node["left"])
        if k == "call" and node["func"].get("name") in (
                "strchr", "strrchr", "strstr", "strdup") \
                and node["args"]:
            return self._buffer_identities(node["args"][0])
        if k == "ternary":
            return (self._buffer_identities(node["then"])
                    | self._buffer_identities(node["els"]))
        if k == "cast":
            return self._buffer_identities(node["operand"])
        if k == "comma":
            return self._buffer_identities(node["right"])
        if k == "assign":
            return self._buffer_identities(node["value"])
        return set()

    def _record_alias_escape(self, node, target_ty, line):
        if node is None or target_ty != "string":
            return
        for ident in self._buffer_identities(node):
            self.event_seq += 1
            self.alias_escapes.append(
                (ident, self.event_seq, line, self.cur_func,
                 self.loop_depth > 0))

    def _record_buffer_mutation(self, node, line):
        for ident in self._buffer_identities(node):
            self.event_seq += 1
            self.buffer_mutations.append(
                (ident, self.event_seq, line, self.cur_func,
                 self.loop_depth > 0))

    @staticmethod
    def _root_name(node):
        while isinstance(node, dict) and node.get(
                "kind") in ("field", "index"):
            node = node["base"]
        if isinstance(node, dict) and node.get(
                "kind") == "ident":
            return node["name"]
        return None

    def _buf_init_state(self, ache, init):
        """Record tail state for a char buffer declaration.
        Only a literal/brace/no initializer zero-fills the
        rest of the capacity in a way the string value plus
        this proof can reproduce."""
        if init is None:
            self._buf_state[ache] = [0, True]
        elif init["kind"] == "strlit":
            self._buf_state[ache] = [
                byte_len(init["text"]), True]
        elif init["kind"] == "initlist":
            by_pos = {}
            pos = 0
            for desig, sub in init["items"]:
                if desig and desig[0] == "index":
                    pos = self.const_eval(desig[1])
                    if pos is None:
                        break
                v = self.const_eval(sub)
                if v is None:
                    break
                by_pos[pos] = v & 0xFF
                pos += 1
            else:
                i = 0
                while by_pos.get(i, 0) != 0:
                    i += 1
                self._buf_state[ache] = [i, True]
                return
            self._buf_state[ache] = [None, False]
        else:
            self._buf_state[ache] = [None, False]

    def _buf_invalidate(self, ache=None):
        if ache is None:
            for state in self._buf_state.values():
                state[0] = None
                state[1] = False
        elif ache in self._buf_state:
            self._buf_state[ache] = [None, False]

    def _buf_read_code(self, ache, ty, icode):
        self.helper("c_byte")
        cap = int(ty.split(":")[1]) \
            if ty.startswith("charbuf:") else 0
        state = self._buf_state.get(ache)
        if cap > 0 and state is not None and state[1]:
            return "c_byte_cap(%s, %s, %d)" % (ache, icode, cap)
        return "c_byte(%s, %s)" % (ache, icode)

    def _scan_buf_mutations(self, nodes):
        names = set()
        user_call = False
        stack = list(nodes)
        while stack:
            e = stack.pop()
            if isinstance(e, dict):
                k = e.get("kind")
                if k == "assign":
                    name = self._root_name(e["target"])
                    if name is not None:
                        names.add(name)
                elif k in ("unary", "postfix") and e.get(
                        "op") in ("++", "--"):
                    name = self._root_name(e["operand"])
                    if name is not None:
                        names.add(name)
                elif k == "call":
                    fname = e["func"].get("name")
                    if fname in (
                            "strcpy", "strcat", "strncpy",
                            "strncat", "sprintf", "snprintf") \
                            and e["args"]:
                        name = self._root_name(e["args"][0])
                        if name is not None:
                            names.add(name)
                    elif fname in self.funcs:
                        user_call = True
                stack.extend(e.values())
            elif isinstance(e, (list, tuple)):
                stack.extend(e)
        return names, user_call

    def _invalidate_loop_buffers(self, *nodes):
        """A mutation later in a loop body reaches reads
        earlier in the body on the next iteration, so tail
        proofs for mutated buffers (and, across a user
        call, every buffer) die at loop entry."""
        names, user_call = self._scan_buf_mutations(nodes)
        if user_call:
            self._buf_invalidate()
        for name in names:
            found = self.lookup(name)
            if found is not None:
                self._buf_invalidate(found[1])

    def _prescan_mutated_buffers(self):
        names = set()
        for kind, payload in self.items:
            if kind == "func":
                found, _call = self._scan_buf_mutations(
                    [self.funcs[payload]["body"]])
                names |= found
        for name in names:
            if name in self.globals:
                self._mutated_buf_aches.add(
                    self.globals[name][1])
            for sname, _ty, ache, _code, _line in \
                    self.static_locals:
                if sname == name:
                    self._mutated_buf_aches.add(ache)

    def _check_aliases(self):
        for ident, seq, line, func, in_loop in \
                self.alias_escapes:
            for m_ident, m_seq, _m_line, m_func, m_loop in \
                    self.buffer_mutations:
                if m_ident != ident:
                    continue
                if ident[0] in ("global", "static"):
                    # Only a mutation in main before the alias
                    # is provably finished: a helper that
                    # mutates then returns/stores an alias can
                    # be called again and stale the first one.
                    dangerous = not (
                        func == "main" and m_func == "main"
                        and m_seq < seq
                        and not in_loop and not m_loop)
                else:
                    dangerous = m_func == func and (
                        m_seq > seq or in_loop or m_loop)
                if dangerous:
                    self.diags.append(Diag(
                        line, "alias-stale",
                        "char buffer %s is aliased here and "
                        "mutated afterwards; the Ache string "
                        "snapshot would go stale. Mutate before "
                        "taking the alias, or read the buffer "
                        "directly" % ident[-1]))
                    break

    def emit_line(self, indent, text):
        self._guard_hoist()
        while self.pending:
            ind, txt = self.pending.pop(0)
            self.out.append("    " * ind + txt)
        self.out.append("    " * indent + text)

    def hoist(self, indent, text):
        self._guard_hoist()
        self.pending.append((indent, text))

    # ----- type resolution -----
    def resolve_base(self, spec, line):
        base = spec["base"]
        if isinstance(base, str):
            return base
        kind = base[0]
        if kind == "typedef":
            if base[1] not in self.typedefs:
                self.diag(line, "unknown-type",
                          "unknown type %s" % base[1])
            return self.typedefs[base[1]]
        if kind == "enum":
            _k, name, items = base
            if items is not None and id(items) not in \
                    self._enum_defs:
                self._enum_defs.add(id(items))
                if name is not None:
                    if name in self._enum_tags:
                        self.diag(line, "syntax",
                                  "redefinition of enum %s; "
                                  "shadowing an enum tag is not "
                                  "converted" % name)
                    self._enum_tags.add(name)
                val = -1
                for iname, ival, iline in items:
                    if iname in self.enum_consts:
                        self.diag(iline, "syntax",
                                  "duplicate enumerator %s"
                                  % iname)
                    if ival is not None:
                        v = self.const_eval(ival)
                        if v is None:
                            self.diag(iline, "unsupported",
                                      "enum value must be a "
                                      "constant")
                        val = v
                    else:
                        val += 1
                    # Enumerators are int; wrap at 32 bits like
                    # the pinned runtime instead of carrying a
                    # wider Python int into comparisons.
                    val = ((val + 2147483648) % 4294967296) \
                        - 2147483648
                    self.enum_consts[iname] = val
            return "i32s"
        if kind == "struct":
            _k, name, fields = base
            if fields is not None:
                if name is None:
                    name = self.fresh("Anon")
                    while name in self.structs:
                        name = self.fresh("Anon")
                self.register_struct(name, fields, line)
            elif name not in self.structs:
                # Forward declaration; a later definition fills
                # it in. Using it as a value type before then is
                # refused in resolve_decl_type.
                self.structs[name] = {
                    "ache": self.ache_name(name, "type"),
                    "fields": [], "defined": False}
            return "struct:" + self.structs[name]["ache"]
        self.diag(line, "unsupported-type", "bad type")

    def register_struct(self, name, fields, line):
        if id(fields) in self._struct_defs:
            return
        self._struct_defs.add(id(fields))
        existing = self.structs.get(name)
        if existing is not None and existing.get("defined"):
            self.diag(line, "syntax",
                      "redefinition of struct %s; shadowing a "
                      "struct tag is not converted" % name)
        if existing is None:
            existing = {"ache": self.ache_name(name, "type"),
                        "fields": [], "defined": False}
            self.structs[name] = existing
        entry = existing
        entry["defined"] = True
        seen = set()
        for spec, decl in fields:
            ty = self.resolve_decl_type(spec, decl, line,
                                        boundary=True)
            fname = decl["name"]
            if fname in seen:
                self.diag(line, "syntax",
                          "duplicate field %s" % fname)
            seen.add(fname)
            if ty == "struct:" + entry["ache"]:
                self.diag(line, "unsupported-type",
                          "recursive struct field is not "
                          "converted")
            if ache_type(ty) is None:
                self.diag(line, "unsupported-type",
                          "struct field of type %s is not "
                          "converted" % ty)
            entry["fields"].append(
                (fname, self.ache_name(fname, "field", name),
                 ty))

    def resolve_decl_type(self, spec, decl, line, boundary=False,
                          param=False):
        base = self.resolve_base(spec, line)
        ptr = decl["ptr"]
        suffix = decl["suffix"]
        if base == "i8u" and (ptr or suffix):
            self.diag(line, "unsupported-type",
                      "unsigned char buffers/pointers are not "
                      "converted (indexing would need unsigned "
                      "bytes); use char, or an unsigned char "
                      "scalar")
        if base.startswith("struct:") and ptr == 0:
            entry = self.struct_entry(base)
            if not entry.get("defined"):
                self.diag(line, "unsupported-type",
                          "incomplete struct type is not "
                          "converted")
        if suffix and suffix[0] == "array":
            size = None
            if suffix[1] is not None:
                size = self.const_eval(suffix[1])
                if size is None or size <= 0 or size > 1000000:
                    self.diag(line, "unsupported",
                              "array size must be a positive "
                              "constant")
            if ptr == 1 and base == "i8s":
                if param:
                    return "strarray:0"
                if boundary:
                    self.diag(line, "container-boundary",
                              "arrays cannot be struct fields")
                return "strarray:%s" % (size or 0)
            if ptr:
                self.diag(line, "unsupported-type",
                          "array of pointers is not converted")
            if boundary and base != "i8s":
                self.diag(line, "container-boundary",
                          "arrays cannot be struct fields "
                          "(Ache arrays hold int or string and "
                          "cannot be fields)")
            if base == "i8s":
                if param:
                    return "string"
                return "charbuf:%s" % (size or 0)
            if base == "string":
                return "strarray:%s" % (0 if param else size or 0)
            if base in INT_TYPES:
                return "array:%s:%s" % (base,
                                        0 if param else size or 0)
            self.diag(line, "unsupported-type",
                      "arrays of %s are not converted (Ache "
                      "arrays hold int or string)" % base)
        if ptr:
            if base == "i8s" and ptr == 1:
                return "string"
            if base == "file" and ptr == 1:
                return "file"
            self.diag(line, "unsupported-type",
                      "pointers are not converted except "
                      "char * strings")
        if base.startswith(("array:", "strarray:")):
            if param:
                return base.rsplit(":", 1)[0] + ":0"
            if boundary:
                self.diag(line, "container-boundary",
                          "arrays cannot cross a function boundary")
        if base == "file":
            self.diag(line, "unsupported-type",
                      "FILE values are not converted; only "
                      "stdout/stderr in fprintf/fputs")
        return base

    def const_eval(self, e):
        if e is None:
            return None
        k = e["kind"]
        if k == "intlit":
            return self.int_literal(e)[0]
        if k == "charlit":
            return e["value"]
        if k == "ident":
            if e["name"] in self.enum_consts:
                return self.enum_consts[e["name"]]
            if e["name"] in PREDEFINED:
                v = PREDEFINED[e["name"]][1]
                return v if isinstance(v, int) else None
            return None
        if k == "unary" and e["op"] in ("-", "+", "~", "!"):
            v = self.const_eval(e["operand"])
            if v is None:
                return None
            return {"-": -v, "+": v, "~": ~v, "!": int(not v)}[
                e["op"]]
        if k == "bin":
            a = self.const_eval(e["left"])
            b = self.const_eval(e["right"])
            if a is None or b is None:
                return None
            op = e["op"]
            if op in ("/", "%"):
                if b == 0:
                    return None
                q = abs(a) // abs(b)
                if (a < 0) != (b < 0):
                    q = -q
                return q if op == "/" else a - q * b
            if op in ("<<", ">>"):
                if b < 0 or b >= 64:
                    return None
                return a << b if op == "<<" else a >> b
            try:
                return {"+": a + b, "-": a - b, "*": a * b,
                        "&": a & b, "|": a | b, "^": a ^ b,
                        "==": int(a == b), "!=": int(a != b),
                        "<": int(a < b), ">": int(a > b),
                        "<=": int(a <= b), ">=": int(a >= b)}[op]
            except KeyError:
                return None
        if k == "cast":
            return self.const_eval(e["operand"])
        if k == "sizeof_type":
            ty = self.resolve_decl_type(e["spec"], e["decl"],
                                        e["line"])
            return self.sizeof_ty(ty, e["line"])
        return None

    def sizeof_ty(self, ty, line):
        if ty in ("i8s", "i8u", "bool"):
            return 1
        if ty in ("i16s", "i16u"):
            return 2
        if ty in ("i32s", "i32u"):
            return 4
        if ty in ("i64s", "double", "string"):
            return 8
        if ty.startswith("charbuf:"):
            return int(ty.split(":")[1])
        if ty.startswith("strarray:"):
            return 8 * int(ty.split(":")[1])
        if ty.startswith("array:"):
            _a, elem, size = ty.split(":")
            return self.sizeof_ty(elem, line) * int(size)
        if ty.startswith("struct:"):
            entry = self.struct_entry(ty)
            if not entry.get("defined"):
                self.diag(line, "unsupported",
                          "sizeof an incomplete struct is not "
                          "converted")
            offset = 0
            align = 1
            for _c, _a, fty in entry["fields"]:
                fa = self._align_of(fty, line)
                align = max(align, fa)
                offset = (offset + fa - 1) // fa * fa
                offset += self.sizeof_ty(fty, line)
            return (offset + align - 1) // align * align
        self.diag(line, "unsupported",
                  "sizeof this type is not converted")

    def _align_of(self, ty, line):
        if ty in ("i8s", "i8u", "bool") \
                or ty.startswith("charbuf:"):
            return 1
        if ty in ("i16s", "i16u"):
            return 2
        if ty in ("i32s", "i32u"):
            return 4
        if ty.startswith("struct:"):
            entry = self.struct_entry(ty)
            return max([self._align_of(f[2], line)
                        for f in entry["fields"]] or [1])
        return 8

    def int_literal(self, e):
        text, suffix = e["text"], e["suffix"]
        try:
            if text.lower().startswith("0x"):
                v = int(text, 16)
                base = 16
            elif len(text) > 1 and text[0] == "0" \
                    and text.isdigit():
                v = int(text, 8)
                base = 8
            elif text.lower().startswith("0b"):
                v = int(text[2:], 2)
                base = 2
            else:
                v = int(text, 10)
                base = 10
        except ValueError:
            self.diag(e["line"], "syntax",
                      "bad integer literal %s" % text)
        if suffix not in ("", "u", "l", "ll", "ul", "lu",
                          "ull", "llu"):
            self.diag(e["line"], "syntax",
                      "bad integer suffix %s" % suffix)
        if "u" in suffix and "l" in suffix:
            self.diag(e["line"], "unsupported-type",
                      "unsigned long literals are unsigned "
                      "64-bit and are not converted")
        if v > 9223372036854775807:
            self.diag(e["line"], "int-range",
                      "integer literal outside int64")
        if "l" in suffix:
            ty = "i64s"
        elif "u" in suffix:
            if v > 4294967295:
                self.diag(e["line"], "unsupported-type",
                          "unsigned literal wider than 32 bits "
                          "is unsigned 64-bit and is not "
                          "converted")
            ty = "i32u"
        elif v <= 2147483647:
            ty = "i32s"
        elif base != 10 and v <= 4294967295:
            ty = "i32u"
        else:
            ty = "i64s"
        return v, ty

    # ----- top level -----
    def run(self):
        toks, includes, macros = tokenize(self.source, self.diags)
        for header, line in includes:
            if header not in INCLUDES:
                self.diags.append(Diag(
                    line, "unsupported-import",
                    "#include <%s> is not converted" % header))
        toks = expand_macros(toks, macros)
        typedef_names = set()
        i = 0
        while i < len(toks):
            if toks[i].kind == "id" and toks[i].val == "typedef":
                names = []
                depth = 0
                j = i + 1
                while j < len(toks) and not (
                        toks[j].val == ";" and depth == 0):
                    if toks[j].val == "{":
                        depth += 1
                    elif toks[j].val == "}":
                        depth -= 1
                    elif depth == 0 and toks[j].kind == "id" \
                            and toks[j].val not in KEYWORDS \
                            and toks[j].val not in TYPE_WORDS:
                        names.append(toks[j].val)
                    j += 1
                if names:
                    typedef_names.add(names[-1])
                i = j
            i += 1
        parser = Parser(toks, self.diags, typedef_names)
        while parser.peek().kind != "eof":
            try:
                self.parse_item(parser)
            except Refuse:
                # resync to next top-level ; or }
                depth = 0
                while parser.peek().kind != "eof":
                    t = parser.next()
                    if t.val == "{":
                        depth += 1
                    elif t.val == "}":
                        depth -= 1
                        if depth <= 0:
                            break
                    elif t.val == ";" and depth == 0:
                        break
                if len(self.diags) > 30:
                    break
        if self.diags:
            return self._fail()
        try:
            self.emit_all()
        except Refuse:
            pass
        if self.diags:
            return self._fail()
        code = "\n".join(self.out).rstrip() + "\n"
        return {"ok": True, "ache_code": code, "diagnostics": []}

    def _fail(self):
        seen = set()
        diags = []
        for d in sorted(self.diags, key=lambda d: d.line):
            key = (d.line, d.code, d.message)
            if key not in seen:
                seen.add(key)
                diags.append(d.as_dict())
        return {"ok": False, "ache_code": None,
                "diagnostics": diags}

    def parse_item(self, p):
        line = p.peek().line
        spec = p.parse_specifiers()
        if p.accept(";"):
            self.resolve_base(spec, line)
            return  # struct/enum declaration only
        decl = p.parse_declarator(abstract_ok=False)
        if decl["suffix"] and decl["suffix"][0] == "func":
            params = decl["suffix"][1]
            if p.at("{"):
                body = p.parse_block()
                self.register_func(spec, decl, params, body, line)
            else:
                p.expect(";")
                self.register_func(spec, decl, params, None, line)
            return
        decls = [(decl, self._maybe_init(p))]
        while p.accept(","):
            d = p.parse_declarator(abstract_ok=False)
            decls.append((d, self._maybe_init(p)))
        p.expect(";")
        if "typedef" in spec["flags"]:
            for d, _init in decls:
                ty = self.resolve_decl_type(spec, d, line)
                if d["name"] in self.typedefs \
                        and self.typedefs[d["name"]] != ty:
                    self.diag(line, "syntax",
                              "redefinition of typedef %s"
                              % d["name"])
                self.typedefs[d["name"]] = ty
            return
        for d, init in decls:
            self.register_global(spec, d, init, line)

    def _maybe_init(self, p):
        if p.accept("="):
            return p.parse_initializer()
        return None

    def register_func(self, spec, decl, params, body, line):
        name = decl["name"]
        ret = self.resolve_decl_type(spec, {"ptr": decl["ptr"],
                                            "suffix": None,
                                            "name": name}, line)
        if ret.startswith(("array:", "strarray:", "charbuf")):
            self.diag(line, "container-boundary",
                      "array return types are not converted")
        plist = []
        param_const = set()
        seen_params = set()
        for pspec, pdecl in params:
            if pdecl["name"] is None:
                self.diag(line, "unsupported",
                          "unnamed parameters are not converted")
            if pdecl["name"] in seen_params:
                self.diag(line, "syntax",
                          "duplicate parameter %s"
                          % pdecl["name"])
            seen_params.add(pdecl["name"])
            if ("const" in pspec["flags"]
                    and pdecl["ptr"] == 0) \
                    or pdecl.get("ptr_const"):
                param_const.add(pdecl["name"])
            # char **argv / char *argv[] special case
            if name == "main" and len(plist) == 1 and (
                    pdecl["ptr"] == 2
                    or (pdecl["ptr"] == 1 and pdecl["suffix"]
                        and pdecl["suffix"][0] == "array")):
                if self.resolve_base(pspec, line) != "i8s":
                    self.diag(line, "unsupported",
                              "main argv must be char **")
                plist.append((pdecl["name"], "argv"))
                continue
            ty = self.resolve_decl_type(pspec, pdecl, line,
                                        param=True)
            if ty.startswith(("array:", "strarray:")):
                param_const.add(pdecl["name"])
            if ty == "void":
                self.diag(line, "unsupported-type",
                          "void parameter is not converted")
            plist.append((pdecl["name"], ty))
        if name == "main":
            self.has_main = True
            if ret not in ("i32s", "void"):
                self.diag(line, "unsupported",
                          "main must return int or void")
            if plist and not (len(plist) == 2
                              and plist[0][1] == "i32s"
                              and plist[1][1] == "argv"):
                self.diag(line, "unsupported",
                          "main must take no parameters or "
                          "(int argc, char **argv)")
        existing = self.funcs.get(name)
        entry = {"ache": self.ache_name(name, "function"),
                 "params": plist, "param_const": param_const,
                 "ret": ret, "body": body, "line": line}
        if existing is not None:
            if [t for _n, t in existing["params"]] != \
                    [t for _n, t in plist] \
                    or existing["ret"] != ret:
                self.diag(line, "syntax",
                          "conflicting declaration of %s" % name)
            if existing["body"] is not None and body is not None:
                self.diag(line, "syntax",
                          "duplicate definition of %s" % name)
            if body is None:
                return
        self.funcs[name] = entry
        if body is not None and (not existing
                                 or existing["body"] is None):
            self.items.append(("func", name))

    def register_global(self, spec, decl, init, line):
        if "extern" in spec["flags"] and init is None:
            return
        ty = self.resolve_decl_type(spec, decl, line)
        if ty == "void":
            self.diag(line, "unsupported-type",
                      "void variable is not converted")
        name = decl["name"]
        const = ("const" in spec["flags"]
                 and decl["ptr"] == 0) \
            or decl.get("ptr_const", False)
        if name in self.globals:
            # Tentative definitions merge; two initializers or
            # conflicting types are a redefinition.
            for idx, (kind, payload) in enumerate(self.items):
                if kind == "global" and payload[0] == name:
                    _n, old_ty, old_init, _c, _l = payload
                    def shape(t):
                        return t.rsplit(":", 1)[0] \
                            if t.endswith(":0") else t
                    if shape(old_ty) != shape(ty):
                        self.diag(line, "syntax",
                                  "conflicting declaration "
                                  "of %s" % name)
                    if old_init is not None and init is not None:
                        self.diag(line, "syntax",
                                  "redefinition of %s" % name)
                    if init is None:
                        return
                    self.items[idx] = (
                        "global", (name, ty, init, const, line))
                    self.globals[name] = (
                        ty, self.globals[name][1], const)
                    return
        self.globals[name] = (ty, self.ache_name(name), const)
        self.items.append(("global", (name, ty, init, const, line)))


    def emit_all(self):
        body_out = self.out
        # structs
        for name, entry in self.structs.items():
            if not entry.get("defined"):
                continue
            fields = ", ".join(
                "%s: %s" % (ache, ache_type(ty))
                for _c, ache, ty in entry["fields"])
            self.out.append("struct %s { %s }" % (entry["ache"],
                                                  fields))
            self.out.append("")
        for kind, payload in self.items:
            if kind == "global":
                self.emit_global(*payload)
        self._prescan_statics()
        self._prescan_mutated_buffers()
        for name, ty, ache, init, line in self.static_locals:
            self.out.append("let mut %s = %s" % (ache, init))
        if self.static_locals:
            self.out.append("")
        for kind, payload in self.items:
            if kind == "func":
                try:
                    self.emit_func(payload)
                except Refuse:
                    pass
        if not self.has_main:
            self.out.append("fn main() {")
            self.out.append("}")
            self.out.append("")
        self._check_aliases()
        helpers = []
        for h in sorted(self.helpers):
            helpers += HELPERS[h]
        self.out = helpers + body_out

    def init_code(self, ty, init, line, indent=0):
        """Ache code for an initializer of type ty."""
        if init is None:
            if ty.startswith("array:"):
                _a, elem, size = ty.split(":")
                if int(size) > 100000:
                    self.diag(line, "unsupported",
                              "array too large to convert")
                return "[" + ", ".join(
                    [zero_code(elem)] * int(size)) + "]"
            if ty.startswith("strarray:"):
                size = int(ty.split(":")[1])
                if size > 100000:
                    self.diag(line, "unsupported",
                              "array too large to convert")
                return "[" + ", ".join(['""'] * size) + "]"
            if ty.startswith("charbuf:"):
                return '""'
            if ty.startswith("struct:"):
                entry = self.struct_entry(ty)
                return "%s(%s)" % (
                    ache_type(ty), ", ".join(
                        self.init_code(f[2], None, line)
                        for f in entry["fields"]))
            return zero_code(ty)
        if init["kind"] == "initlist":
            return self.init_list_code(ty, init, line, indent)
        self._record_alias_escape(init, ty, line)
        if ty.startswith("charbuf:") and init["kind"] == "strlit":
            size = int(ty.split(":")[1])
            if size and byte_len(init["text"]) >= size:
                self.diag(line, "unsupported",
                          "string initializer leaves no room "
                          "for the terminating NUL in the "
                          "buffer")
            return ache_str(init["text"])
        code, ety = self.emit_expr(init, indent)
        return self.convert(code, ety, ty, line)

    def init_list_code(self, ty, init, line, indent):
        items = init["items"]
        if ty.startswith("array:") or ty.startswith("strarray:"):
            if ty.startswith("array:"):
                _a, elem, size = ty.split(":")
            else:
                elem, size = "string", ty.split(":")[1]
            size = int(size)
            values = {}
            pos = 0
            for desig, sub in items:
                if desig and desig[0] == "index":
                    pos = self.const_eval(desig[1])
                    if pos is None:
                        self.diag(line, "unsupported",
                                  "array designator must be "
                                  "constant")
                elif desig:
                    self.diag(line, "unsupported",
                              "field designator in an array "
                              "initializer is not converted")
                if pos < 0 or pos > 100000:
                    self.diag(line, "unsupported",
                              "array designator out of range")
                if size and pos >= size:
                    self.diag(line, "unsupported",
                              "excess elements in array "
                              "initializer")
                values[pos] = self.init_code(elem, sub, line,
                                             indent)
                pos += 1
            if size == 0:
                size = max(values) + 1 if values else 0
            return "[" + ", ".join(
                values.get(i, zero_code(elem))
                for i in range(size)) + "]"
        if ty.startswith("charbuf:"):
            cap = int(ty.split(":")[1])
            by_pos = {}
            pos = 0
            for desig, sub in items:
                if desig and desig[0] == "index":
                    pos = self.const_eval(desig[1])
                    if pos is None or pos < 0:
                        self.diag(line, "unsupported",
                                  "array designator must be a "
                                  "non-negative constant")
                elif desig:
                    self.diag(line, "unsupported",
                              "field designator in a char "
                              "array initializer is not "
                              "converted")
                v = self.const_eval(sub)
                if v is None:
                    self.diag(line, "unsupported",
                              "char array initializer must be "
                              "constant")
                if cap and pos >= cap:
                    self.diag(line, "unsupported",
                              "excess elements in char array "
                              "initializer")
                by_pos[pos] = v & 0xFF
                pos += 1
            # Bytes after the first NUL (or after a gap, which
            # zero-fills) are trailing buffer contents the
            # string representation cannot carry.
            text = []
            i = 0
            while by_pos.get(i, 0) != 0:
                b = by_pos[i]
                text.append(chr(0xDC00 + b) if b >= 0x80
                            else chr(b))
                i += 1
            if any(b != 0 for p2, b in by_pos.items()
                   if p2 > i):
                self.diag(line, "unsupported",
                          "char array initializer has nonzero "
                          "bytes after the terminating NUL; "
                          "trailing buffer contents are not "
                          "converted")
            if cap and i >= cap:
                self.diag(line, "unsupported",
                          "char array initializer leaves no "
                          "room for the terminating NUL")
            return ache_str("".join(text))
        if ty.startswith("struct:"):
            entry = self.struct_entry(ty)
            values = {}
            pos = 0
            for desig, sub in items:
                if desig and desig[0] == "field":
                    names = [f[0] for f in entry["fields"]]
                    if desig[1] not in names:
                        self.diag(line, "unknown-field",
                                  "struct has no field %s"
                                  % desig[1])
                    pos = names.index(desig[1])
                elif desig:
                    self.diag(line, "unsupported",
                              "index designator in a struct "
                              "initializer is not converted")
                if pos >= len(entry["fields"]):
                    self.diag(line, "unsupported",
                              "excess elements in struct "
                              "initializer")
                fty = entry["fields"][pos][2]
                values[pos] = self.init_code(fty, sub, line,
                                             indent)
                pos += 1
            return "%s(%s)" % (ache_type(ty), ", ".join(
                values.get(i, self.init_code(f[2], None, line))
                for i, f in enumerate(entry["fields"])))
        if len(items) == 1 and items[0][0] is None:
            return self.init_code(ty, items[0][1], line, indent)
        self.diag(line, "unsupported",
                  "brace initializer for this type is not "
                  "converted")

    def struct_entry(self, ty):
        ache = ty.split(":", 1)[1]
        for entry in self.structs.values():
            if entry["ache"] == ache:
                return entry
        self.diag(0, "unknown-type", "unknown struct %s" % ache)

    def _init_list_size(self, init, line):
        pos = 0
        size = 0
        for desig, _sub in init["items"]:
            if desig and desig[0] == "index":
                pos = self.const_eval(desig[1])
                if pos is None or pos < 0 or pos > 100000:
                    self.diag(line, "unsupported",
                              "array designator out of range")
            size = max(size, pos + 1)
            pos += 1
        return size

    def _infer_size_ty(self, ty, init, line):
        """Fill in a zero (unspecified) array/buffer size from
        its initializer, honoring designators."""
        if init is None:
            return ty
        if ty.startswith(("array:", "strarray:")) \
                and ty.rsplit(":", 1)[1] == "0" \
                and init["kind"] == "initlist":
            return ty.rsplit(":", 1)[0] + ":" + str(
                self._init_list_size(init, line))
        if ty.startswith("charbuf:") \
                and ty.split(":")[1] == "0":
            if init["kind"] == "strlit":
                return "charbuf:%d" % (byte_len(init["text"]) + 1)
            if init["kind"] == "initlist":
                return "charbuf:%d" % max(
                    1, self._init_list_size(init, line))
        return ty

    def _is_const_init(self, e):
        if e is None:
            return True
        k = e["kind"]
        if k in ("intlit", "floatlit", "charlit", "strlit"):
            return True
        if k == "initlist":
            return all(self._is_const_init(sub)
                       for _d, sub in e["items"])
        return self.const_eval(e) is not None

    def _prescan_statics(self):
        self.scopes = [{}]
        seen_statics = set()
        for kind, payload in self.items:
            if kind != "func":
                continue
            entry = self.funcs[payload]
            self.cur_func = payload
            stack = [entry["body"]]
            while stack:
                e = stack.pop()
                if isinstance(e, dict):
                    if e.get("kind") == "decl" and \
                            "static" in e["spec"]["flags"]:
                        for decl, init in e["decls"]:
                            ty = self.resolve_decl_type(
                                e["spec"], decl, decl["line"])
                            ty = self._infer_size_ty(
                                ty, init, decl["line"])
                            if (payload, decl["name"]) in \
                                    seen_statics:
                                self.diag(
                                    decl["line"], "syntax",
                                    "duplicate static local %s; "
                                    "shadowing a static is not "
                                    "converted" % decl["name"])
                            seen_statics.add(
                                (payload, decl["name"]))
                            ache = self.ache_name(
                                decl["name"], "static", payload)
                            if not self._is_const_init(init):
                                self.diag(
                                    decl["line"], "unsupported",
                                    "static initializer must "
                                    "be constant")
                            self._conditional(
                                decl["line"],
                                "static initializer must be "
                                "constant")
                            try:
                                code = self.init_code(
                                    ty, init, decl["line"])
                            finally:
                                self._leave_conditional()
                            if ty.startswith("charbuf:"):
                                self._buf_init_state(ache, init)
                            self.static_locals.append(
                                (decl["name"], ty, ache, code,
                                 decl["line"]))
                    for v in e.values():
                        stack.append(v)
                elif isinstance(e, (list, tuple)):
                    stack.extend(e)

    def emit_global(self, name, ty, init, const, line):
        self.scopes = [{}]
        ty = self._infer_size_ty(ty, init, line)
        self.globals[name] = (ty, self.globals[name][1], const)
        if not self._is_const_init(init):
            self.diag(line, "unsupported",
                      "global initializer must be constant")
        self._conditional(line,
                          "global initializer must be constant")
        try:
            code = self.init_code(ty, init, line)
        finally:
            self._leave_conditional()
        ache = self.globals[name][1]
        if ty.startswith("charbuf:"):
            self._buf_init_state(ache, init)
        mut = "" if const else "mut "
        self.out.append("let %s%s = %s" % (mut, ache, code))
        self.out.append("")

    def lookup(self, name):
        for scope in reversed(self.scopes):
            if name in scope:
                return scope[name]
        if name in self.globals:
            return self.globals[name]
        return None

    def _stmt_falls_through(self, stmt):
        """May execution entering stmt exit it normally (not via
        return/break/continue)? Conservative: True unless
        provably not."""
        k = stmt["kind"]
        if k in ("return", "break", "continue"):
            return False
        if k == "block":
            return all(self._stmt_falls_through(x)
                       for x in stmt["stmts"])
        if k == "if":
            if stmt["els"] is None:
                return True
            return self._stmt_falls_through(stmt["then"]) \
                or self._stmt_falls_through(stmt["els"])
        if k in ("while", "for"):
            cond = stmt["cond"]
            if cond is not None:
                v = self.const_eval(cond)
                if v is None or v == 0:
                    return True
            # Infinite loop: falls through only via break.
            return self._has_own_break(stmt["body"])
        if k == "dowhile":
            if self._has_own_break(stmt["body"]):
                return True
            if not self._stmt_falls_through(stmt["body"]):
                return False
            v = self.const_eval(stmt["cond"])
            return v is None or v == 0
        if k == "switch":
            groups = stmt["groups"]
            if not any(kind == "default"
                       for labels, _st in groups
                       for kind, _v in labels):
                return True
            # Entry at group i falls out the end if every
            # group from i on may fall through its statements.
            suffix_falls = True
            for _labels, stmts in reversed(groups):
                group_falls = all(
                    self._stmt_falls_through(x) for x in stmts)
                if group_falls and suffix_falls:
                    return True
                suffix_falls = group_falls and suffix_falls
            return False
        return True

    def _has_own_break(self, stmt):
        k = stmt["kind"]
        if k == "break":
            return True
        if k in ("while", "for", "dowhile", "switch"):
            return False
        for v in stmt.values():
            if isinstance(v, dict) and "kind" in v:
                if self._has_own_break(v):
                    return True
            elif isinstance(v, (list, tuple)):
                for item in v:
                    if isinstance(item, dict) and "kind" in item:
                        if self._has_own_break(item):
                            return True
                    elif isinstance(item, (list, tuple)):
                        for sub in item:
                            if isinstance(sub, dict) \
                                    and "kind" in sub \
                                    and self._has_own_break(sub):
                                return True
        return False

    def emit_func(self, name):
        # A global/static buffer mutated anywhere may hold
        # anything by the time this function runs.
        for ache in self._mutated_buf_aches:
            self._buf_invalidate(ache)
        entry = self.funcs[name]
        self.cur_func = name
        self.cur_params = {p for p, _t in entry["params"]}
        self.cur_ret = entry["ret"]
        self.scopes = [{}]
        self.ctx = []
        params = []
        for pname, ty in entry["params"]:
            ache = self.ache_name(pname)
            self.scopes[0][pname] = (
                ty, ache,
                pname in entry.get("param_const", ()))
            if ty == "argv":
                continue
            if name == "main" and len(entry["params"]) == 2:
                continue
            params.append("%s: %s" % (ache, ache_type(ty)))
        # argc from arg_count()
        prelude = []
        for pname, ty in entry["params"]:
            if ty == "argv":
                continue
            if name == "main" and pname == entry["params"][0][0] \
                    and len(entry["params"]) == 2:
                prelude.append("let mut %s = arg_count()"
                               % self.ache_name(pname))
        assigned = set()
        self._collect_assigned(entry["body"], assigned)
        for pname, ty in entry["params"]:
            if ty == "argv":
                continue
            if pname in assigned and not (
                    name == "main" and prelude
                    and pname == entry["params"][0][0]):
                ache = self.ache_name(pname)
                prelude.append("let mut %s = %s" % (ache, ache))
        ret = entry["ret"]
        sig = "fn %s(%s)" % (entry["ache"], ", ".join(params))
        if name == "main":
            sig += " -> int"
        elif ret != "void":
            sig += " -> %s" % ache_type(ret)
        self.out.append(sig + " {")
        for line in prelude:
            self.out.append("    " + line)
        self.emit_block(entry["body"], 1, new_scope=False)
        if name != "main" and ret != "void" \
                and self._stmt_falls_through(entry["body"]):
            self.diag(entry["line"], "unsupported",
                      "function %s may return without a value; "
                      "add an explicit return" % name)
        if name == "main":
            self.out.append("    return 0")
        elif ret != "void":
            self.out.append("    return %s"
                            % self.init_code(ret, None,
                                             entry["line"]))
        self.out.append("}")
        self.out.append("")

    def _collect_assigned(self, e, out):
        # Names whose binding must be mutable: a parameter
        # assigned directly, or through a field/index of it
        # (struct parameters are immutable bindings in Ache
        # until shadowed with let mut, like scalar ones).
        def root(node):
            while isinstance(node, dict) and node.get(
                    "kind") in ("field", "index"):
                node = node["base"]
            if isinstance(node, dict) and node.get(
                    "kind") == "ident":
                return node["name"]
            return None

        if isinstance(e, dict):
            if e.get("kind") == "assign":
                name = root(e["target"])
                if name is not None:
                    out.add(name)
            if e.get("kind") in ("unary", "postfix") \
                    and e.get("op") in ("++", "--"):
                name = root(e["operand"])
                if name is not None:
                    out.add(name)
            if e.get("kind") == "call" \
                    and e["func"].get("name") in (
                        "strcpy", "strcat", "strncpy", "strncat",
                        "sprintf", "snprintf") \
                    and e["args"]:
                name = root(e["args"][0])
                if name is not None:
                    out.add(name)
            for v in e.values():
                self._collect_assigned(v, out)
        elif isinstance(e, (list, tuple)):
            for v in e:
                self._collect_assigned(v, out)

    # ----- statements -----
    def emit_block(self, block, indent, new_scope=True):
        if new_scope:
            self.scopes.append({})
        for stmt in block["stmts"]:
            self.emit_stmt(stmt, indent)
        if new_scope:
            self.scopes.pop()

    def emit_stmt(self, stmt, indent):
        k = stmt["kind"]
        if k == "block":
            self.emit_block(stmt, indent)
        elif k == "empty":
            pass
        elif k == "decl":
            self.emit_decl(stmt, indent)
        elif k == "exprstmt":
            self.emit_expr_stmt(stmt["expr"], indent)
        elif k == "if":
            cond = self.cond_code(stmt["cond"], indent)
            self.emit_line(indent, "if %s {" % cond)
            self.emit_stmt_scoped(stmt["then"], indent + 1)
            if stmt["els"] is not None:
                self.emit_line(indent, "} else {")
                self.emit_stmt_scoped(stmt["els"], indent + 1)
            self.emit_line(indent, "}")
        elif k == "while":
            self._invalidate_loop_buffers(stmt["cond"],
                                          stmt["body"])
            self._check_loop_cond(stmt["cond"], stmt["line"])
            self._conditional(
                stmt["line"],
                "this loop condition needs a hoisted "
                "statement (assignment, putchar, abs of a call, "
                "...), which would run once before the loop "
                "instead of each iteration; restructure with "
                "an explicit loop variable")
            try:
                cond = self.cond_code(stmt["cond"], indent)
            finally:
                self._leave_conditional()
            self.emit_line(indent, "while %s {" % cond)
            self.ctx.append({"type": "loop", "inc": None})
            self.loop_depth += 1
            self.emit_stmt_scoped(stmt["body"], indent + 1)
            self.loop_depth -= 1
            self.ctx.pop()
            self.emit_line(indent, "}")
        elif k == "dowhile":
            self._invalidate_loop_buffers(stmt["body"],
                                          stmt["cond"])
            self._check_loop_cond(stmt["cond"], stmt["line"])
            flag = self.fresh("c_first")
            self.emit_line(indent, "let mut %s = true" % flag)
            self._conditional(
                stmt["line"],
                "this loop condition needs a hoisted "
                "statement, which would run once before the "
                "loop instead of each iteration; restructure "
                "with an explicit loop variable")
            try:
                cond = self.cond_code(stmt["cond"], indent)
            finally:
                self._leave_conditional()
            self.emit_line(indent,
                           "while %s || %s {" % (flag, cond))
            self.emit_line(indent + 1, "%s = false" % flag)
            self.ctx.append({"type": "loop", "inc": None})
            self.loop_depth += 1
            self.emit_stmt_scoped(stmt["body"], indent + 1)
            self.loop_depth -= 1
            self.ctx.pop()
            self.emit_line(indent, "}")
        elif k == "for":
            self.scopes.append({})
            if stmt["init"] is not None:
                self.emit_stmt(stmt["init"], indent)
            self._invalidate_loop_buffers(stmt["cond"],
                                          stmt["body"],
                                          stmt["inc"])
            if stmt["cond"] is not None:
                self._check_loop_cond(stmt["cond"], stmt["line"])
                self._conditional(
                    stmt["line"],
                    "this loop condition needs a hoisted "
                    "statement, which would run once before "
                    "the loop instead of each iteration; "
                    "restructure with an explicit loop "
                    "variable")
                try:
                    cond = self.cond_code(stmt["cond"], indent)
                finally:
                    self._leave_conditional()
            else:
                cond = "true"
            self.emit_line(indent, "while %s {" % cond)
            self.ctx.append({"type": "loop", "inc": stmt["inc"]})
            self.loop_depth += 1
            self.emit_stmt_scoped(stmt["body"], indent + 1)
            self.loop_depth -= 1
            self.ctx.pop()
            if stmt["inc"] is not None:
                self.emit_expr_stmt(stmt["inc"], indent + 1)
            self.emit_line(indent, "}")
            self.scopes.pop()
        elif k == "switch":
            self.emit_switch(stmt, indent)
        elif k == "break":
            if not self.ctx:
                self.diag(stmt["line"], "syntax",
                          "break outside loop or switch")
            top = self.ctx[-1]
            if top["type"] == "switch":
                self.emit_line(indent, "%s = true" % top["flag"])
            else:
                self.emit_line(indent, "break")
        elif k == "continue":
            loop = None
            for c in reversed(self.ctx):
                if c["type"] == "loop":
                    loop = c
                    break
            if loop is None:
                self.diag(stmt["line"], "syntax",
                          "continue outside loop")
            if loop["inc"] is not None:
                self.emit_expr_stmt(loop["inc"], indent)
            self.emit_line(indent, "continue")
        elif k == "return":
            if stmt["expr"] is None:
                if self.cur_func == "main":
                    self.emit_line(indent, "return 0")
                elif self.cur_ret == "void":
                    self.emit_line(indent, "return")
                else:
                    self.emit_line(
                        indent, "return %s" % self.init_code(
                            self.cur_ret, None, stmt["line"]))
            else:
                if self.cur_ret == "void" \
                        and self.cur_func != "main":
                    self.diag(stmt["line"], "type-mismatch",
                              "void function returns a value")
                code, ty = self.emit_expr(stmt["expr"], indent)
                target = "i32s" if self.cur_func == "main" \
                    else self.cur_ret
                self._record_alias_escape(stmt["expr"], target,
                                          stmt["line"])
                code = self.convert(code, ty, target,
                                    stmt["line"])
                self.emit_line(indent, "return %s" % code)
        else:
            self.diag(stmt["line"], "unsupported",
                      "statement %s is not converted" % k)

    def emit_stmt_scoped(self, stmt, indent):
        if stmt["kind"] == "block":
            self.emit_block(stmt, indent)
        else:
            self.scopes.append({})
            self.emit_stmt(stmt, indent)
            self.scopes.pop()

    def _check_loop_cond(self, cond, line):
        bad = []

        def walk(e):
            if isinstance(e, dict):
                if e.get("kind") in ("ternary", "comma"):
                    bad.append(e)
                for v in e.values():
                    walk(v)
            elif isinstance(e, (list, tuple)):
                for v in e:
                    walk(v)
        walk(cond)
        if bad:
            self.diag(line, "unsupported",
                      "ternary/comma in a loop condition is "
                      "not converted")

    def emit_switch(self, stmt, indent):
        code, ty = self.emit_expr(stmt["expr"], indent)
        if ty not in INT_TYPES and ty != "bool":
            self.diag(stmt["line"], "type-mismatch",
                      "switch needs an integer")
        sw = self.fresh("c_sw")
        hit = self.fresh("c_hit")
        done = self.fresh("c_done")
        self.emit_line(indent, "let %s = %s" % (sw, code))
        # hoist declarations in groups
        self.scopes.append({})
        hoisted = {}
        for labels, stmts in stmt["groups"]:
            for s in stmts:
                if s["kind"] == "decl":
                    for decl, _init in s["decls"]:
                        ty2 = self.resolve_decl_type(
                            s["spec"], decl, s["line"])
                        ty2 = self._infer_size_ty(
                            ty2, _init, s["line"])
                        if decl["name"] in hoisted:
                            self.diag(
                                s["line"], "syntax",
                                "redefinition of %s"
                                % decl["name"])
                        if "static" in s["spec"]["flags"]:
                            ache = self.ache_name(
                                decl["name"], "static",
                                self.cur_func)
                        else:
                            ache = self._local_name(
                                decl["name"])
                        hoisted[decl["name"]] = ache
                        const2 = ("const" in s["spec"]["flags"]
                                  and decl["ptr"] == 0) \
                            or decl.get("ptr_const", False)
                        self.scopes[-1][decl["name"]] = (
                            ty2, ache, const2)
                        if "static" not in s["spec"]["flags"]:
                            if ty2.startswith("charbuf:"):
                                self._buf_state[ache] = [0, True]
                            self.emit_line(
                                indent, "let mut %s = %s" % (
                                    ache, self.init_code(
                                        ty2, None, s["line"])))
        # Case values convert to the promoted switch type:
        # switch (unsigned u) case -1: matches UINT_MAX.
        promoted = "i32s" if bits_of(ty) < 32 else ty

        def norm_case(val):
            v = self.const_eval(val)
            if v is None:
                self.diag(stmt["line"], "unsupported",
                          "case label must be constant")
            bits = bits_of(promoted)
            v = v % (1 << bits)
            if not is_unsigned(promoted) \
                    and v >= (1 << (bits - 1)):
                v -= 1 << bits
            return v

        case_values = []
        has_default = False
        for labels, _stmts in stmt["groups"]:
            for kind, val in labels:
                if kind == "case":
                    v = norm_case(val)
                    if v in case_values:
                        self.diag(stmt["line"], "syntax",
                                  "duplicate case value")
                    case_values.append(v)
                else:
                    if has_default:
                        self.diag(stmt["line"], "syntax",
                                  "duplicate default label")
                    has_default = True
        if has_default and case_values:
            any_match = " || ".join(
                "%s == %d" % (sw, v) for v in case_values)
            self.emit_line(indent,
                           "let mut %s = !(%s)" % (hit, any_match))
            # default group must only start via fallthrough or
            # no-match; track with a separate flag below
            self.emit_line(indent, "let mut %s = false" % done)
            started = self.fresh("c_started")
            self.emit_line(indent, "let mut %s = false" % started)
        else:
            self.emit_line(indent, "let mut %s = %s" % (
                hit, "true" if has_default and not case_values
                else "false"))
            self.emit_line(indent, "let mut %s = false" % done)
            started = None
        self.ctx.append({"type": "switch", "flag": done})
        for labels, stmts in stmt["groups"]:
            conds = []
            is_default = False
            for kind, val in labels:
                if kind == "case":
                    conds.append("%s == %d" % (
                        sw, norm_case(val)))
                else:
                    is_default = True
            if started is not None:
                # hit means "no case matched" initially; a case
                # group starts when it matches, default starts
                # when hit and not started, fallthrough when
                # started
                if is_default and not conds:
                    start_cond = "%s && !%s" % (hit, started)
                elif conds:
                    start_cond = " || ".join(conds)
                else:
                    start_cond = "false"
                self.emit_line(
                    indent, "if !%s && (%s || %s) {" % (
                        done, started, start_cond))
                self.emit_line(indent + 1, "%s = true" % started)
            else:
                if conds:
                    self.emit_line(
                        indent, "if !%s && (%s || %s) {" % (
                            done, hit, " || ".join(conds)))
                    self.emit_line(indent + 1,
                                   "%s = true" % hit)
                elif is_default:
                    self.emit_line(
                        indent, "if !%s && %s {" % (done, hit))
            for s in stmts:
                self.emit_line(indent + 1, "if !%s {" % done)
                if s["kind"] == "decl" and hoisted:
                    self.emit_decl(s, indent + 2,
                                   hoisted=hoisted)
                else:
                    self.emit_stmt(s, indent + 2)
                self.emit_line(indent + 1, "}")
            self.emit_line(indent, "}")
        self.ctx.pop()
        self.scopes.pop()

    def emit_decl(self, stmt, indent, hoisted=None):
        spec = stmt["spec"]
        if not stmt["decls"]:
            self.resolve_base(spec, stmt["line"])
            return
        for decl, init in stmt["decls"]:
            line = decl["line"]
            ty = self.resolve_decl_type(spec, decl, line)
            name = decl["name"]
            if ty == "void":
                self.diag(line, "unsupported-type",
                          "void variable is not converted")
            ty = self._infer_size_ty(ty, init, line)
            if ty.startswith(("array:", "strarray:")) \
                    and ty.rsplit(":", 1)[1] == "0":
                self.diag(line, "unsupported",
                          "array size must be known")
            if ty.startswith("charbuf:") \
                    and ty.split(":")[1] == "0":
                self.diag(line, "unsupported",
                          "char array size must be known")
            if name in self.scopes[-1] \
                    and not (hoisted and name in hoisted):
                self.diag(line, "syntax",
                          "redefinition of %s" % name)
            const = (("const" in spec["flags"]
                      and decl["ptr"] == 0)
                     or decl.get("ptr_const", False)) \
                and not ty.startswith("strarray:")
            if "static" in spec["flags"]:
                if hoisted and name in hoisted:
                    ache = hoisted[name]
                else:
                    ache = self.ache_name(name, "static",
                                          self.cur_func)
                self.scopes[-1][name] = (ty, ache, const)
                continue
            if hoisted and name in hoisted:
                ache = hoisted[name]
            else:
                ache = self._local_name(name)
            # The declarator is in scope in its initializer.
            self.scopes[-1][name] = (ty, ache, const)
            if hoisted and name in hoisted:
                if init is not None:
                    code = self.init_code(ty, init, line, indent)
                    self._record_alias_escape(init, ty, line)
                    self.emit_line(indent, "%s = %s" % (ache,
                                                        code))
                    if ty.startswith("charbuf:"):
                        self._buf_init_state(ache, init)
                continue
            code = self.init_code(ty, init, line, indent)
            self._record_alias_escape(init, ty, line)
            mut = "" if const else "mut "
            self.emit_line(indent,
                           "let %s%s = %s" % (mut, ache, code))
            if ty.startswith("charbuf:"):
                self._buf_init_state(ache, init)

    def emit_expr_stmt(self, expr, indent):
        if expr["kind"] == "comma":
            self.emit_expr_stmt(expr["left"], indent)
            self.emit_expr_stmt(expr["right"], indent)
            return
        if expr["kind"] == "assign":
            self.emit_assign(expr, indent, want_value=False)
            return
        if expr["kind"] in ("unary", "postfix") \
                and expr["op"] in ("++", "--"):
            self.emit_incdec(expr, indent)
            return
        code, ty = self.emit_expr(expr, indent)
        if ty != "void":
            # discard value; Ache allows bare expression? use
            # a let binding to be safe for calls with results
            if expr["kind"] == "call":
                tmp = self.fresh()
                self.emit_line(indent,
                               "let %s = %s" % (tmp, code))
            else:
                tmp = self.fresh()
                self.emit_line(indent,
                               "let %s = %s" % (tmp, code))
        else:
            self.emit_line(indent, code)


    # ----- conversion helpers -----
    def norm(self, code, ty):
        if ty in ("i8s", "i16s", "i32s", "i8u", "i16u", "i32u"):
            self.helper("c_norm")
            return "c_%s%s(%s)" % (ty[-1], ty[1:-1], code)
        if ty == "bool":
            self.helper("c_bool")
            return "c_bool(%s)" % code
        return code

    def convert(self, code, from_ty, to_ty, line):
        if from_ty == to_ty:
            return code
        if to_ty == "void":
            return code
        if from_ty == "null" and to_ty == "string":
            return '""'
        if to_ty == "string" and from_ty.startswith("charbuf"):
            return code
        if from_ty == "string" and to_ty.startswith("charbuf"):
            return code
        if to_ty in INT_TYPES or to_ty == "bool":
            if from_ty == "double":
                bounds = {
                    "i8s": (-128, 128), "i8u": (0, 256),
                    "i16s": (-32768, 32768),
                    "i16u": (0, 65536),
                    "i32s": (-2147483648, 2147483648),
                    "i32u": (0, 4294967296),
                    "i64s": (-9223372036854775808,
                             9223372036854775808),
                    "bool": (0, 2),
                }[to_ty]
                if to_ty == "bool":
                    self.helper("c_bool")
                    tmp = self.fresh()
                    self.hoist(self._indent,
                               "let %s = %s" % (tmp, code))
                    return "c_bool(c_b2i(%s != 0.0))" % tmp
                self.helper("c_f2i")
                return "c_f2i(%s, %s.0, %s.0)" % (
                    code, bounds[0], bounds[1])
            if from_ty in INT_TYPES or from_ty == "bool":
                return self.norm(code, to_ty)
        if to_ty == "double" and (from_ty in INT_TYPES
                                  or from_ty == "bool"):
            return "(%s * 1.0)" % code
        if to_ty.startswith("struct:") \
                and from_ty == to_ty:
            return code
        self.diag(line, "type-mismatch",
                  "cannot convert %s to %s" % (from_ty, to_ty))

    _indent = 1

    def cond_code(self, expr, indent):
        code, ty = self.emit_expr(expr, indent)
        if ty == "double":
            return "(%s != 0.0)" % code
        if ty in INT_TYPES or ty == "bool":
            return "(%s != 0)" % code
        self.diag(expr["line"], "type-mismatch",
                  "condition must be a number")

    def common_type(self, a, b):
        if a == "double" or b == "double":
            return "double"
        if a == "i64s" or b == "i64s":
            return "i64s"
        if a == "i32u" or b == "i32u":
            return "i32u"
        return "i32s"

    def has_side_effect(self, e):
        found = []

        def walk(x):
            if isinstance(x, dict):
                if x.get("kind") in ("call", "assign", "comma",
                                     "ternary"):
                    found.append(x)
                if x.get("kind") in ("unary", "postfix") \
                        and x.get("op") in ("++", "--"):
                    found.append(x)
                for v in x.values():
                    walk(v)
            elif isinstance(x, (list, tuple)):
                for v in x:
                    walk(v)
        walk(e)
        return bool(found)

    # ----- expressions -----
    def emit_expr(self, e, indent):
        self._indent = indent
        k = e["kind"]
        if k == "intlit":
            v, ty = self.int_literal(e)
            return str(v), ty
        if k == "charlit":
            return str(e["value"]), "i32s"
        if k == "floatlit":
            if e["suffix"]:
                self.diag(e["line"], "unsupported-type",
                          "float/long double literals are not "
                          "converted; use a plain double "
                          "literal")
            text = e["text"]
            if text.lower().startswith("0x"):
                self.diag(e["line"], "unsupported",
                          "hex float literals are not converted")
            v = float(text)
            if v != v or v in (float("inf"), float("-inf")):
                self.diag(e["line"], "unsupported",
                          "floating literal outside double "
                          "range is not converted")
            return repr(v), "double"
        if k == "strlit":
            return ache_str(e["text"]), "string"
        if k == "ident":
            return self.emit_ident(e, indent)
        if k == "bin":
            return self.emit_bin(e, indent)
        if k == "unary":
            return self.emit_unary(e, indent)
        if k == "postfix":
            self.diag(e["line"], "unsupported",
                      "postfix %s inside an expression is not "
                      "converted; use a statement" % e["op"])
        if k == "assign":
            return self.emit_assign(e, indent, want_value=True)
        if k == "comma":
            self.emit_expr_stmt(e["left"], indent)
            return self.emit_expr(e["right"], indent)
        if k == "ternary":
            return self.emit_ternary(e, indent)
        if k == "cast":
            ty = self.resolve_decl_type(e["spec"], e["decl"],
                                        e["line"])
            code, ety = self.emit_expr(e["operand"], indent)
            if ty == "void":
                tmp = self.fresh()
                self.hoist(indent, "let %s = %s" % (tmp, code))
                return "0", "i32s"
            return self.convert(code, ety, ty, e["line"]), ty
        if k == "sizeof_type":
            ty = self.resolve_decl_type(e["spec"], e["decl"],
                                        e["line"])
            return str(self.sizeof_ty(ty, e["line"])), "i64s"
        if k == "sizeof_expr":
            if e["operand"]["kind"] == "strlit":
                return str(byte_len(e["operand"]["text"]) + 1), \
                    "i64s"
            if e["operand"]["kind"] == "ident":
                found = self.lookup(e["operand"]["name"])
                if found is not None and found[0].startswith(
                        ("array:", "strarray:")) and \
                        found[0].endswith(":0"):
                    return "8", "i64s"
            ty = self.expr_type(e["operand"])
            if ty is None:
                self.diag(e["line"], "unsupported",
                          "sizeof this expression is not "
                          "converted")
            return str(self.sizeof_ty(ty, e["line"])), "i64s"
        if k == "index":
            return self.emit_index(e, indent)
        if k == "field":
            code, ty = self.emit_expr(e["base"], indent)
            if not ty.startswith("struct:"):
                self.diag(e["line"], "type-mismatch",
                          "field access on non-struct")
            entry = self.struct_entry(ty)
            for cname, ache, fty in entry["fields"]:
                if cname == e["name"]:
                    return "%s.%s" % (code, ache), fty
            self.diag(e["line"], "unknown-field",
                      "struct has no field %s" % e["name"])
        if k == "arrow":
            self.diag(e["line"], "unsupported",
                      "pointer field access (->) is not "
                      "converted")
        if k == "call":
            return self.emit_call(e, indent)
        if k == "initlist":
            self.diag(e["line"], "unsupported",
                      "brace initializer in expression position "
                      "is not converted")
        self.diag(e["line"], "unsupported",
                  "expression %s is not converted" % k)

    def expr_type(self, e):
        if e["kind"] == "ident":
            found = self.lookup(e["name"])
            return found[0] if found else None
        if e["kind"] == "strlit":
            return "string"
        if e["kind"] == "index":
            base = self.expr_type(e["base"])
            if base and base.startswith("array:"):
                return base.split(":")[1]
            if base and base.startswith("strarray:"):
                return "string"
            if base and (base.startswith("charbuf")
                         or base == "string"):
                return "i8s"
            return None
        if e["kind"] == "field":
            base = self.expr_type(e["base"])
            if base and base.startswith("struct:"):
                entry = self.struct_entry(base)
                for cname, _a, fty in entry["fields"]:
                    if cname == e["name"]:
                        return fty
            return None
        return None

    def emit_ident(self, e, indent):
        name = e["name"]
        found = self.lookup(name)
        if found is not None:
            ty, ache, _const = found
            if ty.startswith(("array:", "strarray:")):
                self.diag(e["line"], "container-boundary",
                          "array %s cannot be used as a value; "
                          "index it" % name)
            if ty == "argv":
                self.diag(e["line"], "unsupported",
                          "argv can only be indexed")
            return ache, ty
        if name in self.enum_consts:
            return str(self.enum_consts[name]), "i32s"
        if name in PREDEFINED:
            ty, v = PREDEFINED[name]
            if ty == "null":
                return '""', "null"
            if ty == "double":
                if v != v:
                    return "(0.0 / 0.0)", "double"
                if v == float("inf"):
                    return "(1.0 / 0.0)", "double"
                return repr(v), "double"
            return str(v), ty
        if name in ("stdout", "stderr", "stdin"):
            return ache_str(name), "file"
        self.diag(e["line"], "unknown-name",
                  "undeclared name %s" % name)

    def emit_index(self, e, indent):
        base = e["base"]
        if base["kind"] == "ident":
            found = self.lookup(base["name"])
            if found is not None:
                ty, ache, _c = found
                icode, ity = self.emit_expr(e["index"], indent)
                icode = self.convert(icode, ity, "i64s",
                                     e["line"])
                if ty.startswith("array:"):
                    return "%s[%s]" % (ache, icode), \
                        ty.split(":")[1]
                if ty.startswith("strarray:"):
                    return "%s[%s]" % (ache, icode), "string"
                if ty.startswith("charbuf") or ty == "string":
                    return self._buf_read_code(ache, ty,
                                               icode), "i8s"
                if ty == "argv":
                    return "arg(%s)" % icode, "string"
        code, ty = self.emit_expr(base, indent)
        icode, ity = self.emit_expr(e["index"], indent)
        icode = self.convert(icode, ity, "i64s", e["line"])
        if ty == "string" or ty.startswith("charbuf"):
            self.helper("c_byte")
            return "c_byte(%s, %s)" % (code, icode), "i8s"
        self.diag(e["line"], "unsupported",
                  "indexing this value is not converted")

    def emit_unary(self, e, indent):
        op = e["op"]
        if op in ("++", "--"):
            self.diag(e["line"], "unsupported",
                      "prefix %s inside an expression is not "
                      "converted; use a statement" % op)
        if op == "*":
            code, ty = self.emit_expr(e["operand"], indent)
            if ty == "string" or ty.startswith("charbuf"):
                self.helper("c_byte")
                return "c_byte(%s, 0)" % code, "i8s"
            self.diag(e["line"], "unsupported",
                      "pointer dereference is not converted")
        if op == "&":
            self.diag(e["line"], "unsupported",
                      "address-of is not converted; pointers "
                      "stay out of the subset")
        code, ty = self.emit_expr(e["operand"], indent)
        if op == "!":
            if ty == "double":
                self.helper("c_bool")
                return "c_b2i(%s == 0.0)" % code, "i32s"
            if ty in INT_TYPES or ty == "bool":
                self.helper("c_bool")
                return "c_b2i(%s == 0)" % code, "i32s"
            self.diag(e["line"], "type-mismatch",
                      "! needs a number")
        if op == "~":
            if ty not in INT_TYPES:
                self.diag(e["line"], "type-mismatch",
                          "~ needs an integer")
            promoted = "i32s" if bits_of(ty) < 32 else ty
            return self.norm("(~%s)" % code, promoted), promoted
        if op in ("-", "+"):
            if ty == "double":
                # Multiplication, not 0.0 - x: negation must
                # flip the sign of zero (-0.0 stays -0.0).
                return ("(-1.0 * %s)" % code if op == "-"
                        else code), "double"
            if ty in INT_TYPES or ty == "bool":
                promoted = "i32s" if bits_of(ty) < 32 else ty
                if op == "+":
                    return self.norm(code, promoted), promoted
                return self.norm("(0 - %s)" % code,
                                 promoted), promoted
            self.diag(e["line"], "type-mismatch",
                      "unary %s needs a number" % op)
        self.diag(e["line"], "unsupported",
                  "unary %s is not converted" % op)

    def emit_bin(self, e, indent):
        op = e["op"]
        line = e["line"]
        if op in ("&&", "||"):
            lc = self.cond_code(e["left"], indent)
            self._conditional(
                line,
                "the right side of %s needs a hoisted "
                "statement (assignment, ternary, putchar, "
                "abs of a call, ...), which would run "
                "unconditionally instead of short-circuiting; "
                "restructure with an if" % op)
            try:
                rc = self.cond_code(e["right"], indent)
            finally:
                self._leave_conditional()
            self.helper("c_bool")
            ache_op = "&&" if op == "&&" else "||"
            return "c_b2i(%s %s %s)" % (lc, ache_op, rc), "i32s"
        # NULL comparisons against strchr/strstr results
        for side, other in ((e["left"], e["right"]),
                            (e["right"], e["left"])):
            if other["kind"] == "ident" \
                    and other["name"] == "NULL" \
                    and side["kind"] == "call" \
                    and side["func"].get("name") in (
                        "strchr", "strrchr", "strstr"):
                idx, _s = self._str_search_index(side, indent)
                self.helper("c_bool")
                cmp_op = "< 0" if op == "==" else ">= 0"
                if op in ("==", "!="):
                    return "c_b2i(%s %s)" % (idx, cmp_op), "i32s"
        lcode, lty = self.emit_expr(e["left"], indent)
        rcode, rty = self.emit_expr(e["right"], indent)
        if lty == "string" or rty == "string" \
                or lty.startswith("charbuf") \
                or rty.startswith("charbuf") \
                or lty == "null" or rty == "null":
            return self._string_bin(op, lcode, lty, rcode, rty,
                                    line, indent, e)
        if lty not in INT_TYPES and lty != "double" \
                and lty != "bool":
            self.diag(line, "type-mismatch",
                      "operator %s on %s" % (op, lty))
        if rty not in INT_TYPES and rty != "double" \
                and rty != "bool":
            self.diag(line, "type-mismatch",
                      "operator %s on %s" % (op, rty))
        if op in ("<<", ">>"):
            if lty == "double" or rty == "double":
                self.diag(line, "type-mismatch",
                          "shift needs integers")
            promoted = "i32s" if bits_of(lty) < 32 else lty
            self.helper("c_shift")
            fn = "c_shl" if op == "<<" else "c_shr"
            code = "%s(%s, %s, %d)" % (
                fn, self.convert(lcode, lty, promoted, line),
                self.convert(rcode, rty, "i64s", line),
                bits_of(promoted))
            return self.norm(code, promoted), promoted
        common = self.common_type(lty, rty)
        lc = self.convert(lcode, lty, common, line)
        rc = self.convert(rcode, rty, common, line)
        if op in ("==", "!=", "<", ">", "<=", ">="):
            self.helper("c_bool")
            return "c_b2i(%s %s %s)" % (lc, op, rc), "i32s"
        if common == "double":
            if op == "%":
                self.diag(line, "type-mismatch",
                          "% needs integers; fmod is not "
                          "converted")
            return "(%s %s %s)" % (lc, op, rc), "double"
        if op in ("/", "%"):
            self.helper("c_div")
            if common == "i32s" and op == "/":
                code = "c_div32(%s, %s)" % (lc, rc)
            elif op == "/":
                code = "c_div(%s, %s)" % (lc, rc)
            else:
                code = "c_rem(%s, %s)" % (lc, rc)
            return self.norm(code, common), common
        return self.norm("(%s %s %s)" % (lc, op, rc),
                         common), common

    def _string_bin(self, op, lcode, lty, rcode, rty, line,
                    indent, node=None):
        lstr = lty == "string" or lty.startswith("charbuf") \
            or lty == "null"
        rstr = rty == "string" or rty.startswith("charbuf") \
            or rty == "null"
        if op in ("==", "!=") and lstr and rstr:
            # C compares pointers, Ache would compare contents:
            # distinct buffers with equal text, an empty string
            # vs NULL, and a strchr result at the terminator vs
            # NULL would all silently flip. Only the direct
            # strchr/strstr-vs-NULL form (handled in emit_bin)
            # is converted.
            self.diag(line, "unsupported",
                      "string pointer equality is not "
                      "converted (it would compare contents, "
                      "not pointers); use strcmp for content, "
                      "or compare a strchr/strstr call "
                      "directly against NULL")
        if op == "+" and lstr and rty in INT_TYPES:
            if lty == "null":
                self.diag(line, "unsupported",
                          "pointer arithmetic on NULL is not "
                          "converted")
            base = lcode
            if node is not None and self.has_side_effect(
                    node["left"]):
                tmp = self.fresh()
                self.hoist(indent, "let %s = %s"
                           % (tmp, lcode))
                base = tmp
            return "slice(%s, %s, len(%s))" % (
                base, self.convert(rcode, rty, "i64s", line),
                base), "string"
        if op == "+" and rstr and lty in INT_TYPES:
            if rty == "null":
                self.diag(line, "unsupported",
                          "pointer arithmetic on NULL is not "
                          "converted")
            base = rcode
            if node is not None and self.has_side_effect(
                    node["right"]):
                tmp = self.fresh()
                self.hoist(indent, "let %s = %s"
                           % (tmp, rcode))
                base = tmp
            return "slice(%s, %s, len(%s))" % (
                base, self.convert(lcode, lty, "i64s", line),
                base), "string"
        if op in ("<", ">", "<=", ">=") and lstr and rstr:
            self.diag(line, "unsupported",
                      "string pointer comparison is not "
                      "converted; use strcmp")
        self.diag(line, "type-mismatch",
                  "operator %s on strings is not converted" % op)

    def emit_ternary(self, e, indent):
        if self.has_side_effect(e["then"]) or \
                self.has_side_effect(e["els"]):
            # calls are fine (only chosen branch runs); nested
            # ternary/assign/inc would hoist out of the branch
            for branch in (e["then"], e["els"]):
                kinds = []

                def walk(x):
                    if isinstance(x, dict):
                        if x.get("kind") in ("ternary", "assign",
                                             "comma"):
                            kinds.append(x)
                        if x.get("kind") in ("unary", "postfix") \
                                and x.get("op") in ("++", "--"):
                            kinds.append(x)
                        for v in x.values():
                            walk(v)
                    elif isinstance(x, (list, tuple)):
                        for v in x:
                            walk(v)
                walk(branch)
                if kinds:
                    self.diag(e["line"], "unsupported",
                              "nested ternary/assignment inside "
                              "a ternary branch is not converted")
        cond = self.cond_code(e["cond"], indent)
        self._conditional(
            e["line"],
            "a ternary branch needs a hoisted statement "
            "(putchar, exit, abs of a call, ...), which would "
            "run whichever branch is chosen; restructure with "
            "an if statement")
        try:
            tcode, tty = self.emit_expr(e["then"], indent)
            ecode, ety = self.emit_expr(e["els"], indent)
        finally:
            self._leave_conditional()
        strish = ("string", "null")
        if (tty in strish or tty.startswith("charbuf")) \
                and (ety in strish
                     or ety.startswith("charbuf")):
            common = "string"
        elif tty.startswith("struct:") and tty == ety:
            common = tty
        elif tty.startswith("struct:") \
                or ety.startswith("struct:"):
            self.diag(e["line"], "type-mismatch",
                      "ternary branches have different types")
        else:
            common = self.common_type(tty, ety)
        # Conversions that hoist (double -> bool) would also
        # escape the branch; guard them the same way.
        self._conditional(
            e["line"],
            "a ternary branch conversion needs a hoisted "
            "statement, which would run whichever branch is "
            "chosen; restructure with an if statement")
        try:
            tconv = self.convert(tcode, tty, common, e["line"])
            econv = self.convert(ecode, ety, common, e["line"])
        finally:
            self._leave_conditional()
        tmp = self.fresh()
        zero = self.init_code(common, None, e["line"])
        self.hoist(indent, "let mut %s = %s" % (tmp, zero))
        self.hoist(indent, "if %s {" % cond)
        self.hoist(indent + 1, "%s = %s" % (tmp, tconv))
        self.hoist(indent, "} else {")
        self.hoist(indent + 1, "%s = %s" % (tmp, econv))
        self.hoist(indent, "}")
        return tmp, common


    def place(self, target, indent, allow_buffer=False):
        """Returns (read_code, ty, write_fn) where write_fn(code)
        returns a statement string assigning code to the place."""
        k = target["kind"]
        if k == "ident":
            found = self.lookup(target["name"])
            if found is None:
                self.diag(target["line"], "unknown-name",
                          "undeclared name %s" % target["name"])
            ty, ache, const = found
            if const:
                self.diag(target["line"], "const-reassign",
                          "assignment to const %s"
                          % target["name"])
            if ty.startswith(("array:", "strarray:",
                              "charbuf")) \
                    and not (allow_buffer
                             and ty.startswith("charbuf")):
                self.diag(target["line"], "unsupported",
                          "array assignment is not converted")
            return ache, ty, lambda code: "%s = %s" % (ache, code)
        if k == "field":
            if target["base"]["kind"] != "ident":
                self.diag(target["line"], "unsupported",
                          "field assignment needs a variable")
            found = self.lookup(target["base"]["name"])
            if found is not None and found[2]:
                self.diag(target["line"], "const-reassign",
                          "assignment to a field of const %s"
                          % target["base"]["name"])
            base_code, base_ty = self.emit_expr(target["base"],
                                                indent)
            if not base_ty.startswith("struct:"):
                self.diag(target["line"], "type-mismatch",
                          "field assignment on a non-struct")
            entry = self.struct_entry(base_ty)
            for cname, ache, fty in entry["fields"]:
                if cname == target["name"]:
                    if fty.startswith(("array:", "strarray:",
                                       "charbuf")) \
                            and not (allow_buffer
                                     and fty.startswith(
                                         "charbuf")):
                        self.diag(
                            target["line"], "unsupported",
                            "array field assignment is not "
                            "converted")
                    place = "%s.%s" % (base_code, ache)
                    return place, fty, \
                        lambda code, p=place: "%s = %s" % (p, code)
            self.diag(target["line"], "unknown-field",
                      "struct has no field %s" % target["name"])
        if k == "index":
            base = target["base"]
            if base["kind"] == "ident":
                found = self.lookup(base["name"])
                if found is not None:
                    ty, ache, const = found
                    if const:
                        self.diag(target["line"], "const-reassign",
                                  "assignment through const")
                    icode, ity = self.emit_expr(target["index"],
                                                indent)
                    icode = self.convert(icode, ity, "i64s",
                                         target["line"])
                    if self.has_side_effect(target["index"]):
                        tmp = self.fresh()
                        self.hoist(indent, "let %s = %s"
                                   % (tmp, icode))
                        icode = tmp
                    if ty.startswith("array:"):
                        elem = ty.split(":")[1]
                        place = "%s[%s]" % (ache, icode)
                        return place, elem, \
                            lambda code, p=place: \
                            "%s = %s" % (p, code)
                    if ty.startswith("strarray:"):
                        place = "%s[%s]" % (ache, icode)
                        return place, "string", \
                            lambda code, p=place: \
                            "%s = %s" % (p, code)
                    if ty.startswith("charbuf") or ty == "string":
                        if ty == "string":
                            self.diag(
                                target["line"], "unsupported",
                                "writing through a char * alias "
                                "is not converted; use a local "
                                "char buffer")
                        if base["name"] in self.cur_params:
                            self.diag(
                                target["line"], "unsupported",
                                "writing through a char * "
                                "parameter is not converted; "
                                "return the string instead")
                        self.helper("c_setbyte")
                        read = self._buf_read_code(ache, ty,
                                                   icode)
                        cap = int(ty.split(":")[1])

                        def write(code, ache=ache, icode=icode,
                                  cap=cap):
                            return ("%s = c_setbyte(%s, %s, "
                                    "%s, %d)") % (
                                        ache, ache, icode, code,
                                        cap)
                        return read, "i8s", write
            if base["kind"] == "field" \
                    and base["base"]["kind"] == "ident":
                # s.buf[i] = c for a char-buffer struct field
                found = self.lookup(base["base"]["name"])
                if found is not None \
                        and found[0].startswith("struct:"):
                    if found[2]:
                        self.diag(target["line"],
                                  "const-reassign",
                                  "assignment through const")
                    entry = self.struct_entry(found[0])
                    for cname, ache_f, fty in entry["fields"]:
                        if cname != base["name"]:
                            continue
                        if fty == "string":
                            self.diag(
                                target["line"], "unsupported",
                                "writing through a char * "
                                "alias is not converted")
                        if not fty.startswith("charbuf"):
                            break
                        icode, ity = self.emit_expr(
                            target["index"], indent)
                        icode = self.convert(
                            icode, ity, "i64s", target["line"])
                        if self.has_side_effect(
                                target["index"]):
                            tmp = self.fresh()
                            self.hoist(indent, "let %s = %s"
                                       % (tmp, icode))
                            icode = tmp
                        self.helper("c_byte")
                        self.helper("c_setbyte")
                        place = "%s.%s" % (found[1], ache_f)
                        read = "c_byte(%s, %s)" % (place, icode)
                        cap = int(fty.split(":")[1])

                        def write(code, place=place,
                                  icode=icode, cap=cap):
                            return ("%s = c_setbyte(%s, %s, "
                                    "%s, %d)") % (
                                        place, place, icode,
                                        code, cap)
                        return read, "i8s", write
            self.diag(target["line"], "unsupported",
                      "index assignment here is not converted")
        self.diag(target["line"], "unsupported",
                  "assignment target is not converted")

    def _buf_write_transition(self, target, op, value, line):
        """Tail-state transition for buf[i] writes, refusing
        a provably past-the-NUL nonzero write at conversion
        time (the byte has nowhere to live in an Ache
        string). Returns (ache, new state or None to
        invalidate); value is None for ++/--."""
        if target["kind"] != "index" \
                or target["base"]["kind"] != "ident":
            return None, None
        found = self.lookup(target["base"]["name"])
        if found is None or not found[0].startswith(
                "charbuf:"):
            return None, None
        ache = found[1]
        state = self._buf_state.get(ache)
        if state is None or state[0] is None:
            return ache, None
        idx = self.const_eval(target["index"])
        if idx is None:
            return ache, None
        length, trailing = state
        if idx > length:
            if op == "=" and value is not None and \
                    self.const_eval(value) is not None and \
                    self.const_eval(value) & 255 == 0:
                return ache, [length, trailing]
            self.diag(line, "unsupported",
                      "writing past the terminating NUL of "
                      "%s is not converted; the trailing "
                      "buffer bytes cannot be represented"
                      % target["base"]["name"])
        if op != "=":
            if value is None and idx == length:
                return ache, [length + 1, trailing]
            return ache, None
        v = self.const_eval(value)
        if v is None:
            return ache, None
        if idx == length:
            if v & 255 == 0:
                return ache, [length, trailing]
            return ache, [length + 1, trailing]
        if v & 255 == 0:
            # Truncation exposes the old bytes as trailing
            # contents, which are no longer provably zero.
            return ache, [idx, False]
        return ache, [length, trailing]

    def _buf_apply_transition(self, ache, state):
        if ache is None:
            return
        if state is None:
            self._buf_invalidate(ache)
        else:
            self._buf_state[ache] = state

    def emit_assign(self, e, indent, want_value):
        op = e["op"]
        read, ty, write = self.place(e["target"], indent)
        if e["target"]["kind"] == "index":
            self._record_buffer_mutation(e["target"]["base"],
                                         e["line"])
        buf_ache, buf_state = self._buf_write_transition(
            e["target"], op, e["value"], e["line"])
        if op == "=":
            code, ety = self.emit_expr(e["value"], indent)
            self._record_alias_escape(e["value"], ty, e["line"])
            code = self.convert(code, ety, ty, e["line"])
        else:
            base_op = op[:-1]
            fake = node("bin", e["line"], op=base_op,
                        left=node("ident", e["line"],
                                  name="\0place"),
                        right=e["value"])
            # compute with place read as left operand
            code = self._compound(read, ty, base_op, e["value"],
                                  indent, e["line"])
            code = self.convert(code[0], code[1], ty, e["line"])
        stmt = write(code)
        if buf_ache is not None and \
                self.has_side_effect(e["value"]):
            self._buf_invalidate(buf_ache)
        else:
            self._buf_apply_transition(buf_ache, buf_state)
        if want_value:
            self.hoist(indent, stmt)
            return read, ty
        self.emit_line(indent, stmt)
        return read, ty

    def _compound(self, read, ty, op, value, indent, line):
        if ty == "string" or ty.startswith("charbuf"):
            if op == "+":
                code, ety = self.emit_expr(value, indent)
                if ety == "string" or ety.startswith("charbuf"):
                    return "(%s + %s)" % (read, code), "string"
                if ety in INT_TYPES:
                    return "slice(%s, %s, len(%s))" % (
                        read, self.convert(code, ety, "i64s",
                                           line), read), "string"
            self.diag(line, "unsupported",
                      "compound assignment %s= on a string is "
                      "not converted" % op)
        fake_left = node("intlit", line, text="0", suffix="")
        # reuse emit_bin by temporarily binding a fake ident
        self.scopes.append({"\0place": (ty, read, False)})
        try:
            fake = node("bin", line, op=op,
                        left=node("ident", line, name="\0place"),
                        right=value)
            return self.emit_bin(fake, indent)
        finally:
            self.scopes.pop()

    def emit_incdec(self, e, indent):
        read, ty, write = self.place(e["operand"], indent)
        if e["operand"]["kind"] == "index":
            self._record_buffer_mutation(e["operand"]["base"],
                                         e["line"])
        buf_ache, buf_state = self._buf_write_transition(
            e["operand"], e["op"], None, e["line"])
        delta = "1" if e["op"] == "++" else "-1"
        if ty == "string" or ty.startswith("charbuf"):
            if e["operand"]["kind"] == "ident":
                found = self.lookup(e["operand"]["name"])
                if found is not None:
                    self._buf_invalidate(found[1])
            if e["op"] == "++":
                code = "slice(%s, 1, len(%s))" % (read, read)
            else:
                self.diag(e["line"], "unsupported",
                          "pointer decrement is not converted")
            self.emit_line(indent, write(code))
            return
        if ty == "double":
            code = "(%s + %s.0)" % (read, delta)
        elif ty in INT_TYPES or ty == "bool":
            code = self.norm("(%s + %s)" % (read, delta), ty)
        else:
            self.diag(e["line"], "type-mismatch",
                      "%s needs a number" % e["op"])
        self.emit_line(indent, write(code))
        self._buf_apply_transition(buf_ache, buf_state)

    # ----- calls -----
    def emit_call(self, e, indent):
        func = e["func"]
        if func["kind"] != "ident":
            self.diag(e["line"], "unsupported",
                      "function pointer calls are not converted")
        name = func["name"]
        if name in LIBCALLS:
            return self.emit_libcall(name, e, indent)
        if name not in self.funcs:
            self.diag(e["line"], "unknown-call",
                      "call to %s, which is not defined in "
                      "this file" % name)
        entry = self.funcs[name]
        if entry["body"] is None:
            self.diag(e["line"], "unknown-call",
                      "call to %s, which is declared but not "
                      "defined in this file" % name)
        if name == "main":
            self.diag(e["line"], "unsupported",
                      "calling main is not converted")
        args = e["args"]
        params = [p for p in entry["params"] if p[1] != "argv"]
        if len(args) != len(params):
            self.diag(e["line"], "type-mismatch",
                      "%s takes %d arguments, got %d"
                      % (name, len(params), len(args)))
        codes = []
        for arg, (_pname, pty) in zip(args, params):
            if pty.startswith(("array:", "strarray:")) and \
                    arg["kind"] == "ident":
                found = self.lookup(arg["name"])
                if found is not None and found[0].startswith(
                        ("array:", "strarray:")):
                    want = pty.split(":")[0]
                    got = found[0].split(":")[0]
                    elem_w = pty.split(":")[1] if want == "array" else None
                    elem_g = found[0].split(":")[1] if got == "array" else None
                    if want != got or elem_w != elem_g:
                        self.diag(e["line"], "type-mismatch",
                                  "array element type mismatch")
                    codes.append(found[1])
                    continue
            code, aty = self.emit_expr(arg, indent)
            self._record_alias_escape(arg, pty, e["line"])
            code = self.convert(code, aty, pty, e["line"])
            if self.has_side_effect(arg) and len(args) > 1:
                tmp = self.fresh()
                self.hoist(indent, "let %s = %s" % (tmp, code))
                code = tmp
            codes.append(code)
        # The callee may mutate any global/static buffer.
        self._buf_invalidate()
        return "%s(%s)" % (entry["ache"], ", ".join(codes)), \
            entry["ret"]

    def _args(self, e, indent, count=None):
        if count is not None and len(e["args"]) != count:
            self.diag(e["line"], "type-mismatch",
                      "wrong number of arguments")
        out = []
        for arg in e["args"]:
            code, ty = self.emit_expr(arg, indent)
            if self.has_side_effect(arg) and len(e["args"]) > 1:
                tmp = self.fresh()
                self.hoist(indent, "let %s = %s" % (tmp, code))
                code = tmp
            out.append((code, ty))
        return out

    def _str_arg(self, code, ty, line):
        if ty == "null":
            self.diag(line, "unsupported",
                      "passing NULL where a string is "
                      "dereferenced is not converted")
        return self.convert(code, ty, "string", line)

    def _str_search_index(self, e, indent):
        """(index code, string code); arguments evaluated once
        (_args hoists side-effecting ones to temporaries)."""
        name = e["func"]["name"]
        args = self._args(e, indent, 2)
        s = self._str_arg(args[0][0], args[0][1], e["line"])
        if name == "strstr":
            needle = self._str_arg(args[1][0], args[1][1],
                                   e["line"])
            return "index_of(%s, %s)" % (s, needle), s
        c = self.convert(args[1][0], args[1][1], "i64s",
                         e["line"])
        fn = "index_of" if name == "strchr" else "last_index_of"
        # chr(0) traps; searching for NUL finds the terminator.
        # c is a temporary or a pure expression here, so
        # repeating it in the formula evaluates nothing twice.
        return self._strchr_index(s, c, fn, indent), s

    def _strchr_index(self, s, ctmp, fn, indent):
        self.helper("c_bool")
        # index or -1, with c==0 mapping to len(s)
        return ("(c_b2i((%s & 255) == 0) * len(%s) + "
                "c_b2i((%s & 255) != 0) * %s(%s, "
                "chr((%s & 255) + c_b2i((%s & 255) == 0))))"
                ) % (ctmp, s, ctmp, fn, s, ctmp, ctmp)

    def emit_libcall(self, name, e, indent):
        line = e["line"]
        if name in ("printf", "fprintf", "sprintf", "snprintf"):
            return self.emit_printf(name, e, indent)
        if name == "puts":
            args = self._args(e, indent, 1)
            s = self._str_arg(args[0][0], args[0][1], line)
            self.helper("c_write")
            return "c_write(%s + \"\\n\")" % s, "i32s"
        if name == "putchar":
            args = self._args(e, indent, 1)
            c = self.convert(args[0][0], args[0][1], "i64s",
                             line)
            tmp = self.fresh()
            self.hoist(indent, "let %s = %s & 255" % (tmp, c))
            self.hoist(indent,
                       "let %s_ok = write_bytes(\"/dev/stdout\", "
                       "[%s])" % (tmp, tmp))
            return tmp, "i32s"
        if name in ("fputs", "fputc"):
            args = self._args(e, indent, 2)
            stream = e["args"][1]
            if stream.get("name") not in ("stdout", "stderr"):
                self.diag(line, "unsupported",
                          "%s to a file stream is not "
                          "converted; stdout/stderr only" % name)
            err = stream.get("name") == "stderr"
            if name == "fputs":
                self.helper("c_ewrite" if err else "c_write")
                fn = "c_ewrite" if err else "c_write"
                s = self._str_arg(args[0][0], args[0][1], line)
                return "%s(%s)" % (fn, s), "i32s"
            c = self.convert(args[0][0], args[0][1], "i64s",
                             line)
            tmp = self.fresh()
            self.hoist(indent, "let %s = %s & 255" % (tmp, c))
            self.hoist(
                indent,
                "let %s_ok = write_bytes(\"/dev/%s\", [%s])"
                % (tmp, "stderr" if err else "stdout", tmp))
            return tmp, "i32s"
        if name == "strlen":
            args = self._args(e, indent, 1)
            s = self._str_arg(args[0][0], args[0][1], line)
            return "len(%s)" % s, "i64s"
        if name in ("strcmp", "strncmp"):
            args = self._args(e, indent,
                              2 if name == "strcmp" else 3)
            a = self._str_arg(args[0][0], args[0][1], line)
            b = self._str_arg(args[1][0], args[1][1], line)
            self.helper("c_strcmp")
            if name == "strncmp":
                n = self.convert(args[2][0], args[2][1], "i64s",
                                 line)
                tmp = self.fresh()
                self.hoist(indent, "let mut %s = %s" % (tmp, n))
                self.hoist(indent, "if %s < 0 {" % tmp)
                self.hoist(indent + 1,
                           "%s = 9223372036854775807" % tmp)
                self.hoist(indent, "}")
                a = "slice(%s, 0, min(%s, len(%s)))" % (a, tmp, a)
                b = "slice(%s, 0, min(%s, len(%s)))" % (b, tmp, b)
            return "c_strcmp(%s, %s)" % (a, b), "i32s"
        if name in ("strcpy", "strcat", "strncpy", "strncat"):
            return self._str_copy(name, e, indent)
        if name in ("strchr", "strrchr", "strstr"):
            idx, s = self._str_search_index(e, indent)
            self.helper("c_setbyte")
            # Not found (NULL in C) becomes "".
            return "c_strfrom(%s, %s)" % (s, idx), "string"
        if name == "strdup":
            args = self._args(e, indent, 1)
            return self._str_arg(args[0][0], args[0][1],
                                 line), "string"
        if name in ("atoi", "atol", "atoll"):
            args = self._args(e, indent, 1)
            s = self._str_arg(args[0][0], args[0][1], line)
            self.helper("c_atoi")
            ty = "i32s" if name == "atoi" else "i64s"
            return self.norm("c_atoi(%s)" % s, ty), ty
        if name == "atof":
            args = self._args(e, indent, 1)
            s = self._str_arg(args[0][0], args[0][1], line)
            self.helper("c_atof")
            return "c_atof(%s)" % s, "double"
        if name in ("abs", "labs", "llabs"):
            args = self._args(e, indent, 1)
            ty = "i32s" if name == "abs" else "i64s"
            v = self.convert(args[0][0], args[0][1], ty, line)
            self.helper("c_bool")
            if self.has_side_effect(e["args"][0]):
                tmp = self.fresh()
                self.hoist(indent, "let %s = %s" % (tmp, v))
                v = tmp
            # abs(INT_MIN) wraps instead of trapping; the
            # norm brings 2147483648 back to INT_MIN, matching
            # the -fwrapv profile.
            return self.norm(
                "c_b2i(%s < 0) * (0 - %s) + "
                "c_b2i(%s >= 0) * %s" % (v, v, v, v), ty), ty
        if name == "exit":
            args = self._args(e, indent, 1)
            v = self.convert(args[0][0], args[0][1], "i64s",
                             line)
            self.hoist(indent, "exit(%s)" % v)
            return "0", "void"
        if name in ("sqrt", "floor", "ceil", "fabs"):
            args = self._args(e, indent, 1)
            v = self.convert(args[0][0], args[0][1], "double",
                             line)
            fn = "abs" if name == "fabs" else name
            return "%s(%s)" % (fn, v), "double"
        if name == "pow":
            args = self._args(e, indent, 2)
            base = self.convert(args[0][0], args[0][1], "double",
                                line)
            exp_node = e["args"][1]
            exp_val = self.const_eval(exp_node)
            if exp_val is None and exp_node["kind"] == \
                    "floatlit" and float(exp_node["text"]) == 0.5:
                return "sqrt(%s)" % base, "double"
            if exp_val is not None and 0 <= exp_val <= 16:
                if exp_val == 0:
                    return "1.0", "double"
                tmp = self.fresh()
                self.hoist(indent, "let %s = %s" % (tmp, base))
                return "(" + " * ".join([tmp] * exp_val) + ")", \
                    "double"
            self.diag(line, "unsupported",
                      "pow with a non-constant exponent is not "
                      "converted")
        if name in ("isdigit", "isalpha", "isspace", "isalnum",
                    "isupper", "islower", "toupper", "tolower"):
            args = self._args(e, indent, 1)
            v = self.convert(args[0][0], args[0][1], "i64s",
                             line)
            self.helper("c_bool")
            if self.has_side_effect(e["args"][0]):
                tmp = self.fresh()
                self.hoist(indent, "let %s = %s" % (tmp, v))
                v = tmp
            if name in ("toupper", "tolower"):
                # EOF (-1) passes through unchanged.
                if name == "toupper":
                    return ("(%s + c_b2i(%s >= 97 && %s <= 122) "
                            "* -32)") % (v, v, v), "i32s"
                return ("(%s + c_b2i(%s >= 65 && %s <= 90) "
                        "* 32)") % (v, v, v), "i32s"
            tmp = "(%s & 255)" % v
            exprs = {
                "isdigit": "is_digit(%s)" % tmp,
                "isalpha": "is_alpha(%s)" % tmp,
                "isspace": "is_space(%s)" % tmp,
                "isalnum": "(is_digit(%s) || is_alpha(%s))"
                           % (tmp, tmp),
                "isupper": "(%s >= 65 && %s <= 90)" % (tmp, tmp),
                "islower": "(%s >= 97 && %s <= 122)" % (tmp, tmp),
            }
            return "c_b2i(%s)" % exprs[name], "i32s"
        if name == "assert":
            if len(e["args"]) != 1:
                self.diag(line, "type-mismatch",
                          "assert takes one argument")
            cond = self.cond_code(e["args"][0], indent)
            self.hoist(indent, "if !(%s) {" % cond)
            self.hoist(indent + 1,
                       "eprint(\"assertion failed\")")
            self.hoist(indent + 1, "exit(1)")
            self.hoist(indent, "}")
            return "0", "void"
        self.diag(line, "unsupported",
                  "%s is not converted" % name)

    def _str_copy(self, name, e, indent):
        line = e["line"]
        dst = e["args"][0]
        if dst["kind"] == "ident" \
                and dst["name"] in self.cur_params:
            self.diag(line, "unsupported",
                      "%s into a char * parameter is an "
                      "out-parameter buffer and is not "
                      "converted; return the string instead"
                      % name)
        read, ty, write = self.place(dst, indent,
                                     allow_buffer=True)
        if not ty.startswith("charbuf"):
            self.diag(line, "unsupported",
                      "%s destination must be a local char "
                      "buffer; writing through a char * alias "
                      "is not converted" % name)
        self._record_buffer_mutation(dst, line)
        src_code, src_ty = self.emit_expr(e["args"][1], indent)
        src = self._str_arg(src_code, src_ty, line)
        if name == "strcpy":
            new = src
        elif name == "strcat":
            new = "(%s + %s)" % (read, src)
        else:
            n_code, n_ty = self.emit_expr(e["args"][2], indent)
            n = self.convert(n_code, n_ty, "i64s", line)
            tmp = self.fresh()
            self.hoist(indent, "let mut %s = %s" % (tmp, n))
            self.hoist(indent, "if %s < 0 {" % tmp)
            self.hoist(indent + 1,
                       "%s = 9223372036854775807" % tmp)
            self.hoist(indent, "}")
            piece = "slice(%s, 0, min(%s, len(%s)))" % (
                src, tmp, src)
            new = piece if name == "strncpy" else \
                "(%s + %s)" % (read, piece)
        self.helper("c_setbyte")
        cap = int(ty.split(":")[1])
        self.hoist(indent, write(
            "c_checkcap(%s, %d)" % (new, cap)))
        if dst["kind"] == "ident":
            found = self.lookup(dst["name"])
            if found is not None:
                self._buf_invalidate(found[1])
        return read, "string"


    def emit_printf(self, name, e, indent):
        line = e["line"]
        args = e["args"]
        stream_err = False
        dst = None
        size_code = None
        if name == "fprintf":
            if len(args) < 2:
                self.diag(line, "type-mismatch",
                          "fprintf needs a stream and format")
            stream = args[0]
            if stream.get("name") == "stderr":
                stream_err = True
            elif stream.get("name") != "stdout":
                self.diag(line, "unsupported",
                          "fprintf to a file stream is not "
                          "converted; stdout/stderr only")
            fmt_node, fmt_args = args[1], args[2:]
        elif name in ("sprintf", "snprintf"):
            dst = args[0]
            if name == "snprintf":
                size_code, size_ty = self.emit_expr(args[1],
                                                    indent)
                size_code = self.convert(size_code, size_ty,
                                         "i64s", line)
                fmt_node, fmt_args = args[2], args[3:]
            else:
                fmt_node, fmt_args = args[1], args[2:]
        else:
            fmt_node, fmt_args = args[0], args[1:]
        if fmt_node["kind"] != "strlit":
            self.diag(line, "unsupported",
                      "printf format must be a string literal")
        fmt = fmt_node["text"]
        specs = self._parse_format(fmt, line)
        needed = sum(1 + (1 if s["width"] == "*" else 0)
                     + (1 if s["prec"] == "*" else 0)
                     for s in specs if s["conv"] != "%")
        if needed != len(fmt_args):
            self.diag(line, "type-mismatch",
                      "printf format needs %d arguments, got %d"
                      % (needed, len(fmt_args)))
        if dst is not None and any(
                sp["conv"] == "c" for sp in specs):
            self.diag(line, "unsupported",
                      "sprintf/snprintf %c is not converted "
                      "(a NUL byte cannot be stored in the "
                      "Ache string buffer)")
        arg_iter = iter(fmt_args)
        pieces = []
        pos = 0
        for spec in specs:
            if spec["start"] > pos:
                pieces.append(ache_str(fmt[pos:spec["start"]]))
            pos = spec["end"]
            if spec["conv"] == "%":
                pieces.append('"%"')
                continue
            width = spec["width"]
            prec = spec["prec"]
            flags = str(spec["flags"])
            if width == "*":
                w_node = next(arg_iter)
                w_code, w_ty = self.emit_expr(w_node, indent)
                if w_ty not in INT_TYPES and w_ty != "bool":
                    self.diag(line, "type-mismatch",
                              "printf * width needs an int")
                w_code = self.convert(w_code, w_ty, "i64s", line)
                tmp = self.fresh()
                ftmp = self.fresh()
                self.hoist(indent, "let mut %s = %s"
                           % (tmp, w_code))
                self.hoist(indent, "let mut %s = %s"
                           % (ftmp, flags))
                self.hoist(indent, "if %s < 0 {" % tmp)
                self.hoist(indent + 1, "%s = 0 - %s" % (tmp, tmp))
                self.hoist(indent + 1, "%s = %s | 1"
                           % (ftmp, ftmp))
                self.hoist(indent, "}")
                width = tmp
                flags = ftmp
            if prec == "*":
                p_node = next(arg_iter)
                p_code, p_ty = self.emit_expr(p_node, indent)
                if p_ty not in INT_TYPES and p_ty != "bool":
                    self.diag(line, "type-mismatch",
                              "printf * precision needs an int")
                p_code = self.convert(p_code, p_ty, "i64s", line)
                tmp = self.fresh()
                default = 6 if spec["conv"] in "fFeEgG" else -1
                self.hoist(indent, "let mut %s = %s"
                           % (tmp, p_code))
                self.hoist(indent, "if %s < 0 {" % tmp)
                self.hoist(indent + 1, "%s = %d" % (tmp, default))
                self.hoist(indent, "}")
                prec = tmp
            arg = next(arg_iter)
            code, ty = self.emit_expr(arg, indent)
            if self.has_side_effect(arg):
                tmp = self.fresh()
                self.hoist(indent, "let %s = %s" % (tmp, code))
                code = tmp
            pieces.append(self._format_piece(
                spec, code, ty, width, prec, flags, line))
        if pos < len(fmt):
            pieces.append(ache_str(fmt[pos:]))
        if dst is None and any(isinstance(pc, tuple)
                               for pc in pieces):
            # %c can emit a NUL byte, which no Ache string can
            # hold: write the pieces sequentially instead of
            # concatenating them.
            self.helper("c_ewrite" if stream_err else "c_write")
            fn = "c_ewrite" if stream_err else "c_write"
            path = "/dev/stderr" if stream_err else "/dev/stdout"
            total = self.fresh()
            self.hoist(indent, "let mut %s = 0" % total)
            for pc in pieces:
                if not isinstance(pc, tuple):
                    if pc != '""':
                        self.hoist(
                            indent, "%s = %s + %s(%s)"
                            % (total, total, fn, pc))
                    continue
                _tag, byte_code, width_code, flags_code = pc
                btmp = self.fresh()
                self.hoist(indent, "let %s = %s & 255"
                           % (btmp, byte_code))
                pad = "max(%s - 1, 0)" % width_code
                self.hoist(indent, "if (%s & 1) != 0 {"
                           % flags_code)
                ok = self.fresh()
                self.hoist(indent + 1,
                           "let %s = write_bytes(\"%s\", [%s])"
                           % (ok, path, btmp))
                self.hoist(indent + 1,
                           "%s = %s + 1 + %s(repeat(\" \", %s))"
                           % (total, total, fn, pad))
                self.hoist(indent, "} else {")
                self.hoist(indent + 1,
                           "%s = %s + %s(repeat(\" \", %s))"
                           % (total, total, fn, pad))
                ok = self.fresh()
                self.hoist(indent + 1,
                           "let %s = write_bytes(\"%s\", [%s])"
                           % (ok, path, btmp))
                self.hoist(indent + 1, "%s = %s + 1"
                           % (total, total))
                self.hoist(indent, "}")
            return total, "i32s"
        if not pieces:
            pieces = ['""']
        text = " + ".join(pieces)
        if dst is not None:
            if dst["kind"] == "ident" \
                    and dst["name"] in self.cur_params:
                self.diag(line, "unsupported",
                          "sprintf into a char * parameter is "
                          "an out-parameter buffer and is not "
                          "converted; return the string instead")
            read, ty, write = self.place(dst, indent,
                                         allow_buffer=True)
            if not ty.startswith("charbuf"):
                self.diag(line, "unsupported",
                          "sprintf destination must be a local "
                          "char buffer; writing through a char * "
                          "alias is not converted")
            self._record_buffer_mutation(dst, line)
            self.helper("c_setbyte")
            cap = int(ty.split(":")[1])
            tmp = self.fresh()
            self.hoist(indent, "let %s = %s" % (tmp, text))
            if size_code is not None:
                stmp = self.fresh()
                self.hoist(indent, "let mut %s = %s"
                           % (stmp, size_code))
                self.hoist(indent, "if %s < 0 {" % stmp)
                self.hoist(indent + 1,
                           "%s = 9223372036854775807" % stmp)
                self.hoist(indent, "}")
                self.hoist(indent, "if %s > 0 {" % stmp)
                self.hoist(indent + 1, write(
                    "c_checkcap(slice(%s, 0, "
                    "min(%s - 1, len(%s))), %d)"
                    % (tmp, stmp, tmp, cap)))
                self.hoist(indent, "}")
            else:
                self.hoist(indent, write(
                    "c_checkcap(%s, %d)" % (tmp, cap)))
            if dst["kind"] == "ident":
                found = self.lookup(dst["name"])
                if found is not None:
                    self._buf_invalidate(found[1])
            return "len(%s)" % tmp, "i32s"
        self.helper("c_ewrite" if stream_err else "c_write")
        fn = "c_ewrite" if stream_err else "c_write"
        return "%s(%s)" % (fn, text), "i32s"

    def _parse_format(self, fmt, line):
        specs = []
        i = 0
        while i < len(fmt):
            if fmt[i] != "%":
                i += 1
                continue
            start = i
            i += 1
            if i < len(fmt) and fmt[i] == "%":
                specs.append({"conv": "%", "start": start,
                              "end": i + 1, "width": 0, "prec": -1,
                              "flags": 0, "length": ""})
                i += 1
                continue
            flags = 0
            while i < len(fmt) and fmt[i] in "-+ #0":
                flags |= {"-": 1, "+": 2, " ": 4, "0": 8,
                          "#": 16}[fmt[i]]
                i += 1
            width = 0
            if i < len(fmt) and fmt[i] == "*":
                width = "*"
                i += 1
            else:
                while i < len(fmt) and fmt[i].isdigit():
                    width = width * 10 + int(fmt[i])
                    i += 1
            prec = -1
            if i < len(fmt) and fmt[i] == ".":
                i += 1
                if i < len(fmt) and fmt[i] == "*":
                    prec = "*"
                    i += 1
                else:
                    prec = 0
                    while i < len(fmt) and fmt[i].isdigit():
                        prec = prec * 10 + int(fmt[i])
                        i += 1
            length = ""
            while i < len(fmt) and fmt[i] in "hlztjL":
                length += fmt[i]
                i += 1
            if i >= len(fmt):
                self.diag(line, "syntax",
                          "printf format ends with %")
            conv = fmt[i]
            i += 1
            if conv not in "difFeEgGscuxXo":
                self.diag(line, "unsupported",
                          "printf %%%s is not converted" % conv)
            if isinstance(width, int) and width > 1000000:
                self.diag(line, "unsupported",
                          "printf width too large")
            if isinstance(prec, int) and prec > 2000:
                self.diag(line, "unsupported",
                          "printf precision too large")
            specs.append({"conv": conv, "start": start, "end": i,
                          "width": width, "prec": prec,
                          "flags": flags, "length": length})
        return specs

    def _format_piece(self, spec, code, ty, width, prec, flags,
                      line):
        conv = spec["conv"]
        length = spec["length"]
        if conv in "di":
            target = {"": "i32s", "hh": "i8s", "h": "i16s",
                      "l": "i64s", "ll": "i64s", "z": "i64s",
                      "t": "i64s"}.get(length)
            if target is None:
                self.diag(line, "unsupported",
                          "printf length %s is not converted"
                          % length)
            if ty not in INT_TYPES and ty != "bool":
                self.diag(line, "type-mismatch",
                          "printf %%%s needs an integer "
                          "argument" % conv)
            v = self.convert(code, ty, target, line)
            self.helper("c_fmt_int")
            return "c_fmt_int(%s, %s, %s, %s)" % (
                v, width, prec, flags)
        if conv in "uxXo":
            target = {"": "i32u", "hh": "i8u", "h": "i16u",
                      "l": "i64s", "ll": "i64s", "z": "i64s",
                      "t": "i64s"}.get(length)
            if target is None:
                self.diag(line, "unsupported",
                          "printf length %s is not converted"
                          % length)
            if ty not in INT_TYPES and ty != "bool":
                self.diag(line, "type-mismatch",
                          "printf %%%s needs an integer "
                          "argument" % conv)
            v = self.convert(code, ty, target, line)
            base = {"u": 10, "x": 16, "X": 16, "o": 8}[conv]
            upper = "true" if conv == "X" else "false"
            self.helper("c_fmt_int")
            return "c_fmt_uint(%s, %s, %s, %s, %d, %s)" % (
                v, width, prec, flags, base, upper)
        if conv in "fFeEgG":
            if length not in ("", "l"):
                self.diag(line, "unsupported",
                          "printf length %s is not converted"
                          % length)
            if ty != "double":
                self.diag(line, "type-mismatch",
                          "printf %%%s needs a double argument"
                          % conv)
            v = code
            mode = 0 if conv in "fF" else 1 if conv in "eE" else 2
            upper = "true" if conv in "FEG" else "false"
            p = prec if prec != -1 else 6
            self.helper("c_fmt_float")
            return "c_fmt_float(%s, %s, %s, %s, %d, %s)" % (
                v, p, width, flags, mode, upper)
        if conv == "s":
            if length:
                self.diag(line, "unsupported",
                          "printf %%ls is not converted")
            v = self._str_arg(code, ty, line)
            self.helper("c_fmt_str")
            return "c_fmt_str(%s, %s, %s, %s)" % (
                v, width, prec, flags)
        if conv == "c":
            if ty not in INT_TYPES and ty != "bool":
                self.diag(line, "type-mismatch",
                          "printf %%c needs an integer argument")
            v = self.convert(code, ty, "i64s", line)
            return ("chr", v, width, flags)
        self.diag(line, "unsupported",
                  "printf %%%s is not converted" % conv)


LIBCALLS = {
    "printf", "fprintf", "sprintf", "snprintf", "puts",
    "putchar", "fputs", "fputc", "strlen", "strcmp", "strncmp",
    "strcpy", "strcat", "strncpy", "strncat", "strchr",
    "strrchr", "strstr", "strdup", "atoi", "atol", "atoll",
    "atof", "abs", "labs", "llabs", "exit", "sqrt", "floor",
    "ceil", "fabs", "pow", "isdigit", "isalpha", "isspace",
    "isalnum", "isupper", "islower", "toupper", "tolower",
    "assert", "malloc", "calloc", "realloc", "free", "qsort",
    "scanf", "fscanf", "gets", "fgets", "memcpy", "memset",
    "memcmp", "strtok", "rand", "srand", "time",
}


def convert_c(source, name="library"):
    return Converter(source, name).run()
