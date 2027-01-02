"""Python -> Ache conversion engine.

This is the implementation behind the MCP ``convert_library`` tool.
It is deliberately not a user-facing CLI: agents call it through the
MCP server in ``server.py`` (see docs/mcp.md).

Contract: convert what is provably equivalent, refuse the rest with a
per-line diagnostic. Never emit silently-wrong code. A refusal is a
successful answer; a wrong conversion is a bug.

Where Python and Ache semantics differ but a scalar/array helper can
bridge them exactly (codepoint string indexing, negative indices,
insertion-ordered dict keys, live list iteration, stepped ranges,
optional string-method arguments, and/or as values, ...), the
converter emits that helper. Where no exact bridge exists (struct
aliasing, method mutation of self, f-string !r, ...), it refuses.
"""

import ast

# Scalar parameters/returns, plus read-only list[int]/list[str]
# parameters (Ache [int]/[string] immutable views). List returns,
# dict parameters/returns, and mutation through a list parameter
# are refused, not faked.
SCALARS = {"int": "int", "float": "float", "str": "string", "bool": "bool"}
BUILTINS = {
    "print", "len", "push", "pop", "remove_at", "insert", "clear",
    "truncate", "swap", "read_file", "write_file", "arg", "arg_count",
    "byte_at", "slice", "eprint", "exit", "map_new", "map_get",
    "map_has", "map_set", "map_len", "join", "split", "chr", "str",
    "parse_int", "starts_with", "contains", "index_of",
    "last_index_of", "index_of_from", "count", "is_digit", "is_alpha",
    "is_space", "is_nan", "is_inf", "is_finite", "floor", "ceil",
    "sqrt", "ends_with", "replace", "repeat", "trim", "trim_chars",
    "pad_left", "pad_right", "upper", "lower", "map_keys",
    "parse_float", "str_float", "fields", "env_get", "env_has",
    "append_file", "sort", "read_line", "read_stdin", "write_bytes", "append_bytes",
    "make_executable", "now_ms", "monotonic_ms", "sleep_ms", "abs",
    "min", "max", "sort_strings", "reverse", "list_dir", "path_join",
    "path_dir", "path_base", "path_ext", "path_stem", "to_bytes",
    "from_bytes", "file_exists", "is_dir", "is_file", "file_size",
    "mkdir", "remove_file", "rename_file",
}
BUILTINS |= {"map_remove", "is_upper", "is_lower", "is_hex_digit", "map_get_or", "to_int", "to_float", "parse_int_or", "parse_float_or", "round", "trunc", "strip_prefix", "strip_suffix", "split_once", "rsplit_once", "trim_start", "trim_end", "lines", "env_set", "env_unset", "cwd", "chdir", "pid", "gcd", "lcm", "clamp", "signum", "pow_int", "capitalize", "is_alnum", "file_readable", "is_symlink", "file_mode", "set_file_mode", "mkdir_all", "copy_file", "copy", "map_values", "read_bytes", "random_bytes", "remove_dir", "arena_mark", "arena_reset", "arena_promote", "proc_run", "send", "recv", "close", "umask_set", "rlimit_get", "rlimit_set", "peak_rss_bytes", "cpu_time_ms", "symlink_create", "fifo_create", "map_get_opt"}
RESERVED = BUILTINS | {
    "fn", "let", "mut", "if", "else", "while", "for", "in", "return",
    "break", "continue", "struct", "enum", "match", "true", "false",
    "and", "or", "not", "main", "map", "Option", "Result",
    "Ok", "Err", "void", "never", "array",
}
NUMERIC = ("int", "float")
# Names Python itself binds before the module runs. An annotation
# mentioning one of these evaluates fine even if the module later
# shadows the name, and a body referring to one resolves to the
# builtin until the shadowing definition executes.
PY_BUILTINS = {
    "int", "float", "str", "bool", "list", "dict", "set", "tuple",
    "frozenset", "bytes", "bytearray", "complex", "object", "type",
    "len", "print", "abs", "min", "max", "chr", "ord", "sum",
    "sorted", "reversed", "range", "round", "repr", "input", "open",
    "enumerate", "zip", "map", "filter", "any", "all", "isinstance",
    "issubclass", "super", "iter", "next", "id", "hash", "callable",
    "getattr", "setattr", "hasattr", "delattr", "vars", "dir",
    "globals", "locals", "eval", "exec", "compile", "format",
    "ascii", "bin", "hex", "oct", "pow", "divmod", "memoryview",
    "property", "staticmethod", "classmethod", "slice", "Ellipsis",
    "NotImplemented", "True", "False", "None",
}
# Builtins that are types, so naming or unioning them in an
# evaluated annotation cannot raise.
PY_TYPE_BUILTINS = {
    "int", "float", "str", "bool", "list", "dict", "set", "tuple",
    "frozenset", "bytes", "bytearray", "complex", "object", "type",
    "memoryview", "slice", "range", "property", "staticmethod",
    "classmethod",
}


def is_list(t):
    return isinstance(t, str) and t.startswith("list[")


def elem_of(t):
    return t[5:-1] if is_list(t) else None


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
    parts = []
    buf = []
    for ch in s:
        if ord(ch) < 0x20 and ch not in "\n\t\r" or ord(ch) == 0x7f:
            if buf:
                parts.append('"' + "".join(buf) + '"')
                buf = []
            parts.append("chr(%d)" % ord(ch))
        elif ch == '"':
            buf.append('\\"')
        elif ch == "\\":
            buf.append("\\\\")
        elif ch == "\n":
            buf.append("\\n")
        elif ch == "\t":
            buf.append("\\t")
        elif ch == "\r":
            buf.append("\\r")
        else:
            buf.append(ch)
    if buf or not parts:
        parts.append('"' + "".join(buf) + '"')
    return "(" + " + ".join(parts) + ")" if len(parts) > 1 \
        else parts[0]


class Converter:
    def __init__(self, source, name="library"):
        self.source = source
        self.name = name
        self.diags = []
        self.helpers = set()
        self.functions = {}      # name -> (param types, return type)
        self.classes = {}        # name -> [(field, ache type)]
        self.methods = {}        # (class, method) -> fn name
        self.method_sig = {}     # (class, method) -> (arity, return)
        self.globals = set()
        self.out = []
        self.temp = 0
        # dict name -> name of the parallel insertion-order key list.
        # Ache map_keys is sorted; Python dicts preserve insertion
        # order, so every converted dict carries its key order.
        self.dict_order = {}
        self.module_env = {}
        self.module_order = {}
        self.keys_source = {}    # keys-view var -> dict var
        self.param_structs = set()  # struct params incl. self
        self.param_lists = set()  # read-only list params
        self.order_declared = set()
        self.in_stmt_call = False
        self.scope_declared = set()
        self.module_declared = set()
        self.self_type = None
        self.top_order = {}      # top-level name -> body index
        self.top_idx = -1

    def shadowed_before_current(self):
        """Top-level names already bound when the definition
        being converted runs; a name defined later still
        resolves to the builtin at that point."""
        return {name for name, idx in self.top_order.items()
                if idx < self.top_idx}

    def diag(self, node, code, message):
        line = getattr(node, "lineno", 0) or 0
        self.diags.append(Diag(line, code, message))
        raise Refuse(message)

    def fresh(self, prefix):
        self.temp += 1
        return "__py_%s_%d" % (prefix, self.temp)

    def helper(self, name):
        self.helpers.add(name)
        return "__py_" + name

    # ---------- small node utilities ----------
    def const_int(self, node):
        if isinstance(node, ast.Constant) and \
                isinstance(node.value, int) and \
                not isinstance(node.value, bool):
            return node.value
        if isinstance(node, ast.UnaryOp) and \
                isinstance(node.op, ast.USub):
            v = self.const_int(node.operand)
            if v is not None:
                return -v
        return None

    def const_eval_int(self, node):
        """Exact Python value of a constant int expression, or
        None. Used to refuse provable int64 overflow at convert
        time instead of emitting wrapping Ache arithmetic."""
        v = self.const_int(node)
        if v is not None:
            return v
        if isinstance(node, ast.UnaryOp):
            a = self.const_eval_int(node.operand)
            if a is None:
                return None
            if isinstance(node.op, ast.UAdd):
                return a
            if isinstance(node.op, ast.Invert):
                return ~a
            return None
        if isinstance(node, ast.BinOp):
            a = self.const_eval_int(node.left)
            b = self.const_eval_int(node.right)
            if a is None or b is None:
                return None
            if a.bit_length() > 127 or b.bit_length() > 127:
                return None
            try:
                if isinstance(node.op, ast.Add):
                    return a + b
                if isinstance(node.op, ast.Sub):
                    return a - b
                if isinstance(node.op, ast.Mult):
                    return a * b
                if isinstance(node.op, ast.FloorDiv) and b:
                    return a // b
                if isinstance(node.op, ast.Mod) and b:
                    return a % b
                if isinstance(node.op, ast.Pow) and 0 <= b <= 128:
                    return a ** b
                if isinstance(node.op, ast.LShift) and 0 <= b <= 128:
                    return a << b
                if isinstance(node.op, ast.RShift) and b >= 0:
                    return a >> b
                if isinstance(node.op, ast.BitAnd):
                    return a & b
                if isinstance(node.op, ast.BitOr):
                    return a | b
                if isinstance(node.op, ast.BitXor):
                    return a ^ b
            except (OverflowError, ValueError):
                return None
        return None

    def check_const_range(self, node):
        v = self.const_eval_int(node)
        if v is not None and not (-2**63 <= v < 2**63):
            self.diag(node, "int-range",
                      "constant integer expression overflows "
                      "int64; Python arbitrary precision is "
                      "not converted")

    def is_pure(self, node):
        """No side effects and no traps worth duplicating: safe to
        emit twice (chained comparisons, and/or values, dict.get)."""
        if isinstance(node, (ast.Constant, ast.Name)):
            return True
        if isinstance(node, ast.Attribute):
            return self.is_pure(node.value)
        if isinstance(node, ast.Subscript):
            return self.is_pure(node.value) and \
                self.is_pure(node.slice)
        if isinstance(node, ast.Slice):
            return all(x is None or self.is_pure(x) for x in
                       (node.lower, node.upper, node.step))
        if isinstance(node, ast.BinOp):
            return self.is_pure(node.left) and \
                self.is_pure(node.right)
        if isinstance(node, ast.UnaryOp):
            return self.is_pure(node.operand)
        if isinstance(node, ast.BoolOp):
            return all(self.is_pure(v) for v in node.values)
        if isinstance(node, ast.Compare):
            return self.is_pure(node.left) and all(
                self.is_pure(c) for c in node.comparators)
        if isinstance(node, ast.IfExp):
            return all(self.is_pure(x) for x in
                       (node.test, node.body, node.orelse))
        if isinstance(node, ast.JoinedStr):
            return all(isinstance(v, ast.Constant) or
                       self.is_pure(v.value) for v in node.values)
        if isinstance(node, (ast.List, ast.Tuple)):
            return all(self.is_pure(e) for e in node.elts)
        return False

    def literal_non_ascii(self, node):
        """True when a string expression provably contains a
        non-ASCII character in one of its literal parts."""
        if isinstance(node, ast.Constant) and \
                isinstance(node.value, str):
            return any(ord(c) > 127 for c in node.value)
        if isinstance(node, ast.JoinedStr):
            return any(isinstance(v, ast.Constant) and
                       isinstance(v.value, str) and
                       any(ord(c) > 127 for c in v.value)
                       for v in node.values)
        if isinstance(node, ast.BinOp):
            return self.literal_non_ascii(node.left) or \
                self.literal_non_ascii(node.right)
        if isinstance(node, ast.IfExp):
            return self.literal_non_ascii(node.body) or \
                self.literal_non_ascii(node.orelse)
        if isinstance(node, ast.BoolOp):
            return any(self.literal_non_ascii(v)
                       for v in node.values)
        return False

    def need(self, node, args, lo, hi, what):
        if not lo <= len(args) <= hi:
            self.diag(node, "arity",
                      "%s takes %s argument(s), got %d; extra "
                      "arguments are never dropped" %
                      (what, lo if lo == hi else "%d-%d" % (lo, hi),
                       len(args)))

    def check_name(self, node, name):
        if name.startswith("__py_"):
            self.diag(node, "reserved-name",
                      "names starting with __py_ are reserved for "
                      "converted helpers")
        if name in RESERVED:
            self.diag(node, "reserved-name",
                      "name %r collides with an Ache builtin/keyword"
                      % name)

    # ---------- type inference (lite, fail-closed) ----------
    def ann_type(self, node, ann, allow_list=False):
        """Annotation -> Ache scalar/struct type or refuse."""
        if ann is None:
            return None
        if isinstance(ann, ast.Name):
            if ann.id in SCALARS:
                return SCALARS[ann.id]
            if ann.id in self.classes:
                return ann.id
            self.diag(node, "unsupported-type",
                      "type %r cannot cross an Ache function boundary "
                      "yet (scalars and structs only)" % ann.id)
        if isinstance(ann, ast.Subscript):
            if allow_list and isinstance(ann.value, ast.Name) and \
                    ann.value.id == "list" and \
                    isinstance(ann.slice, ast.Name) and \
                    ann.slice.id in ("int", "str"):
                return "list[%s]" % SCALARS[ann.slice.id]
            self.diag(node, "unsupported-type",
                      "only read-only list[int]/list[str] parameters "
                      "cross an Ache function boundary in this "
                      "converter; list returns and dicts do not")
        self.diag(node, "unsupported-type", "unsupported annotation")

    def check_evaluated_annotation(self, node, ann, known,
                                   shadowed=frozenset()):
        """Refuse an annotation Python evaluates at this point
        unless evaluating it is provably side-effect-free and
        cannot raise: a constant (string annotations are not
        evaluated at all), an already-bound name or builtin, a
        generic alias like list[int], or a union of types.
        Anything else (a call, an unknown name, subscripting a
        variable) would be silently dropped by conversion.
        ``known`` holds names bound before the annotation runs;
        ``shadowed`` holds known names bound to non-type values,
        which cannot be subscripted or unioned."""
        def type_like(a, allow_string=False, allow_tuple=True):
            if isinstance(a, ast.Constant):
                return a.value is None or (allow_string and
                                           isinstance(a.value, str))
            if isinstance(a, ast.Name):
                return (a.id in PY_TYPE_BUILTINS and
                        a.id not in shadowed) or \
                    (a.id in self.classes and a.id in known)
            if isinstance(a, ast.Subscript):
                return subscript_ok(a)
            if isinstance(a, ast.BinOp) and \
                    isinstance(a.op, ast.BitOr):
                # A tuple is not a type: (int, str) | float
                # raises TypeError in Python, unlike a tuple
                # inside a generic alias slice.
                return type_like(a.left, allow_tuple=False) and \
                    type_like(a.right, allow_tuple=False)
            if isinstance(a, ast.Tuple):
                return allow_tuple and all(
                    type_like(e, allow_string) for e in a.elts)
            return False

        def subscript_ok(a):
            # Only the builtin generic aliases are subscriptable;
            # a plain user class is not (C[int] raises TypeError
            # unless the class defines __class_getitem__).
            v = a.value
            if not isinstance(v, ast.Name):
                return False
            if v.id not in ("list", "dict", "set", "tuple",
                            "frozenset", "type") or \
                    v.id in shadowed:
                return False
            return type_like(a.slice, allow_string=True)

        def evaluated(a):
            if isinstance(a, ast.Constant):
                return True
            if isinstance(a, ast.Name):
                return a.id in known or a.id in PY_BUILTINS
            if isinstance(a, ast.Subscript):
                return subscript_ok(a)
            if isinstance(a, ast.Tuple):
                return all(evaluated(e) for e in a.elts)
            if isinstance(a, ast.BinOp) and \
                    isinstance(a.op, ast.BitOr):
                return type_like(a)
            return False

        if not evaluated(ann):
            self.diag(node, "unsupported-type",
                      "this annotation is evaluated in Python "
                      "here, so dropping it could drop a "
                      "NameError or a side effect; only constants, "
                      "already-defined names, builtin types, and "
                      "generic aliases like list[int] convert")

    def infer_param(self, fn, arg, default):
        t = self.ann_type(fn, arg.annotation, allow_list=True)
        if t:
            return t
        if default is not None:
            t = self.literal_type(default)
            if t:
                return t
        # Usage evidence inside the body. Only conclusive
        # evidence counts: x * 2 could be int, float, string, or
        # list, so numeric literals prove nothing.
        evidence = set()
        for n in ast.walk(fn):
            if isinstance(n, ast.BinOp) and isinstance(n.op, ast.Add):
                for side, other in ((n.left, n.right), (n.right, n.left)):
                    if isinstance(side, ast.Name) and side.id == arg.arg:
                        if self.literal_type(other) == "string":
                            evidence.add("string")
            if isinstance(n, ast.Compare):
                sides = [n.left] + list(n.comparators)
                for i, s in enumerate(sides):
                    if isinstance(s, ast.Name) and s.id == arg.arg:
                        for o in sides:
                            if self.literal_type(o) == "string":
                                evidence.add("string")
            if isinstance(n, ast.Call) and isinstance(n.func, ast.Name):
                if n.func.id in ("ord",) and n.args and \
                        isinstance(n.args[0], ast.Name) and \
                        n.args[0].id == arg.arg:
                    evidence.add("string")
            if isinstance(n, ast.Call) and isinstance(
                    n.func, ast.Attribute) and \
                    isinstance(n.func.value, ast.Name) and \
                    n.func.value.id == arg.arg and \
                    n.func.attr in ("upper", "lower", "strip",
                                    "lstrip", "rstrip", "split",
                                    "rsplit", "join", "replace",
                                    "find", "rfind", "count", "index",
                                    "startswith", "endswith"):
                evidence.add("string")
        evidence.discard("bool")
        if len(evidence) == 1:
            return evidence.pop()
        if "int" in evidence and "float" in evidence:
            return "float"
        self.diag(fn, "ambiguous-type",
                  "cannot infer type of parameter %r of %s; annotate "
                  "it (int/float/str/bool)" % (arg.arg, fn.name))

    def literal_type(self, node):
        if isinstance(node, ast.Constant):
            v = node.value
            if isinstance(v, bool):
                return "bool"
            if isinstance(v, int):
                return "int"
            if isinstance(v, float):
                return "float"
            if isinstance(v, str):
                return "string"
        return None

    def infer_return(self, fn, env):
        t = self.ann_type(fn, fn.returns)
        if t:
            return t
        # Rough local env so `return a or b` / `return xs[0]`-shaped
        # returns can be typed; anything unprovable is refused.
        local = dict(env)
        for n in ast.walk(fn):
            if isinstance(n, ast.Assign) and len(n.targets) == 1 and \
                    isinstance(n.targets[0], ast.Name):
                lt = self.type_hint(n.value, local)
                if lt:
                    local[n.targets[0].id] = lt
        types = set()
        has_value = False
        for n in ast.walk(fn):
            if isinstance(n, ast.Return) and n.value is not None:
                has_value = True
                lt = self.type_hint(n.value, local)
                if lt:
                    types.add(lt)
        if not has_value:
            return None
        if len(types) == 1:
            t = types.pop()
            if is_list(t) or t in ("map", "keys"):
                self.diag(fn, "container-boundary",
                          "returning a list/dict cannot cross an "
                          "Ache function boundary in this converter")
            return t
        if types == {"int", "float"}:
            return "float"
        self.diag(fn, "ambiguous-type",
                  "cannot infer return type of %s; annotate it" % fn.name)

    def type_hint(self, node, env):
        if isinstance(node, ast.Constant):
            return self.literal_type(node)
        if isinstance(node, ast.Name):
            return env.get(node.id)
        if isinstance(node, ast.List):
            if not node.elts:
                return None
            ets = {self.type_hint(e, env) for e in node.elts}
            if len(ets) == 1:
                et = ets.pop()
                if et in ("int", "string", "float", "bool"):
                    return "list[%s]" % et
            return "list[object]"
        if isinstance(node, ast.Dict):
            return "map"
        if isinstance(node, ast.JoinedStr):
            return "string"
        if isinstance(node, ast.BoolOp):
            ts = {self.type_hint(v, env) for v in node.values}
            if len(ts) == 1:
                return ts.pop()
            if ts <= {"bool", None} and "bool" in ts:
                return "bool"
            return None
        if isinstance(node, ast.IfExp):
            a = self.type_hint(node.body, env)
            b = self.type_hint(node.orelse, env)
            return a if a == b else None
        if isinstance(node, ast.Compare):
            return "bool"
        if isinstance(node, ast.UnaryOp):
            if isinstance(node.op, ast.Not):
                return "bool"
            t = self.type_hint(node.operand, env)
            if isinstance(node.op, ast.Invert):
                return "int"
            return "int" if t == "bool" else t
        if isinstance(node, ast.BinOp):
            lt = self.type_hint(node.left, env)
            rt = self.type_hint(node.right, env)
            if isinstance(node.op, ast.Div):
                return "float"
            if isinstance(node.op, ast.Add):
                if lt == "string" and rt == "string":
                    return "string"
                if is_list(lt) and lt == rt:
                    return lt
            if isinstance(node.op, ast.Mult):
                if lt == "string" and rt in ("int", "bool"):
                    return "string"
                if rt == "string" and lt in ("int", "bool"):
                    return "string"
                if is_list(lt) and rt in ("int", "bool"):
                    return lt
                if is_list(rt) and lt in ("int", "bool"):
                    return rt
            if isinstance(node.op, (ast.LShift, ast.RShift,
                                    ast.BitAnd, ast.BitOr, ast.BitXor)):
                return "int"
            if lt == "float" or rt == "float":
                return "float"
            if lt in ("int", "bool") and rt in ("int", "bool"):
                return "int"
            return None
        if isinstance(node, ast.Subscript):
            bt = self.type_hint(node.value, env)
            if isinstance(node.slice, ast.Slice):
                return bt if bt == "string" or is_list(bt) else None
            if bt == "string" or bt == "keys":
                return "string"
            if is_list(bt):
                return elem_of(bt)
            if bt == "map":
                return "int"
            return None
        if isinstance(node, ast.Attribute):
            bt = self.type_hint(node.value, env)
            if bt in self.classes:
                for fname, ftype in self.classes[bt]:
                    if fname == node.attr:
                        return ftype
            return None
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Name):
            f = node.func.id
            if f in ("len", "ord", "int"):
                return "int"
            if f in ("str", "chr"):
                return "string"
            if f == "float":
                return "float"
            if f == "bool":
                return "bool"
            if f == "abs" and node.args:
                t = self.type_hint(node.args[0], env)
                return "int" if t == "bool" else t
            if f in ("min", "max") and node.args:
                return self.type_hint(node.args[0], env)
            if f in self.functions:
                return self.functions[f][1]
            if f in self.classes:
                return f
            return None
        if isinstance(node, ast.Call) and isinstance(
                node.func, ast.Attribute):
            m = node.func.attr
            ot = self.type_hint(node.func.value, env)
            if m in ("split", "rsplit", "keys"):
                return "list[string]" if m != "keys" else "keys"
            if m in ("upper", "lower", "strip", "lstrip", "rstrip",
                     "join", "replace"):
                return "string"
            if m in ("find", "rfind", "count", "index", "get"):
                return "int"
            if m in ("startswith", "endswith"):
                return "bool"
            if m == "pop":
                return elem_of(ot) if is_list(ot) else None
            if m == "copy":
                return "list[string]" if ot == "keys" else ot
            if ot in self.classes and (ot, m) in self.method_sig:
                return self.method_sig[(ot, m)][1]
            return None
        return None

    # ---------- expressions ----------
    def expr(self, node, env):
        """env: name -> ache type hint used for method dispatch."""
        m = getattr(self, "e_" + type(node).__name__, None)
        if m is None:
            self.diag(node, "unsupported",
                      "unsupported expression: %s" % type(node).__name__)
        return m(node, env)

    def check_string_literal(self, node, s):
        """Refuse string literals Ache cannot represent.
        A lone surrogate (e.g. '\\ud800') would otherwise be
        copied into the generated code, which then cannot
        even be encoded as UTF-8."""
        if "\x00" in s:
            self.diag(node, "unsupported",
                      "string literal containing NUL cannot be "
                      "represented in an Ache string")
        if any(0xD800 <= ord(c) <= 0xDFFF for c in s):
            self.diag(node, "unsupported",
                      "string literal containing a lone "
                      "surrogate cannot be represented in an "
                      "Ache string")

    def e_Constant(self, node, env):
        v = node.value
        if isinstance(v, bool):
            return "true" if v else "false"
        if isinstance(v, int):
            if not (-2**63 <= v < 2**63):
                self.diag(node, "int-range",
                          "integer literal outside int64")
            return str(v)
        if isinstance(v, float):
            r = repr(v)
            if "e" in r or "inf" in r or "nan" in r:
                self.diag(node, "float-literal",
                          "float literal %r not supported" % r)
            return r if "." in r else r + ".0"
        if isinstance(v, str):
            self.check_string_literal(node, v)
            return ache_str(v)
        self.diag(node, "unsupported", "unsupported constant %r" % (v,))

    def e_Name(self, node, env):
        if node.id.startswith("__py_"):
            self.diag(node, "reserved-name",
                      "names starting with __py_ are reserved for "
                      "converted helpers")
        if node.id in RESERVED and node.id not in env:
            self.diag(node, "reserved-name",
                      "name %r collides with an Ache builtin/keyword"
                      % node.id)
        return node.id

    def numeric(self, node, env, s=None, t=None):
        """Expression string with bool widened to int (Python
        arithmetic treats True as 1; Ache bool is not a number)."""
        if s is None:
            s = self.expr(node, env)
        if t is None:
            t = self.type_hint(node, env)
        if t == "bool":
            return "%s(%s)" % (self.helper("bool_int"), s)
        return s

    def binop(self, node, env, left_s=None, left_t=None):
        self.check_const_range(node)
        op = node.op
        lt = left_t if left_t is not None else \
            self.type_hint(node.left, env)
        rt = self.type_hint(node.right, env)
        l = left_s if left_s is not None else self.expr(node.left, env)
        r = self.expr(node.right, env)
        ln = self.numeric(node.left, env, l, lt)
        rn = self.numeric(node.right, env, r, rt)
        if isinstance(op, ast.Add):
            if lt == "string" and rt == "string":
                return "(%s + %s)" % (l, r)
            if is_list(lt) and lt == rt and \
                    elem_of(lt) in ("int", "string"):
                return "%s(%s, %s)" % (
                    self.helper("concat_" + elem_of(lt)), l, r)
            if lt in ("int", "bool") and rt in ("int", "bool"):
                return "%s(%s, %s)" % (self.helper("add"), ln, rn)
            if lt in NUMERIC + ("bool",) and rt in NUMERIC + ("bool",):
                return "(%s + %s)" % (ln, rn)
            self.diag(node, "type-mismatch",
                      "cannot prove + operands are both numbers, "
                      "both strings, or same-type lists")
        if isinstance(op, ast.Sub):
            if lt in ("int", "bool") and rt in ("int", "bool"):
                return "%s(%s, %s)" % (self.helper("sub"), ln, rn)
            if lt in NUMERIC + ("bool",) and rt in NUMERIC + ("bool",):
                return "(%s - %s)" % (ln, rn)
            self.diag(node, "type-mismatch", "- needs numbers")
        if isinstance(op, ast.Mult):
            if lt == "string" and rt in ("int", "bool"):
                return "repeat(%s, %s)" % (l, rn)
            if rt == "string" and lt in ("int", "bool"):
                return "repeat(%s, %s)" % (r, ln)
            if is_list(lt) and rt in ("int", "bool") and \
                    elem_of(lt) in ("int", "string"):
                return "%s(%s, %s)" % (
                    self.helper("repeat_list_" + elem_of(lt)), l, rn)
            if is_list(rt) and lt in ("int", "bool") and \
                    elem_of(rt) in ("int", "string"):
                return "%s(%s, %s)" % (
                    self.helper("repeat_list_" + elem_of(rt)), r, ln)
            if lt in ("int", "bool") and rt in ("int", "bool"):
                return "%s(%s, %s)" % (self.helper("mul"), ln, rn)
            if lt in NUMERIC + ("bool",) and rt in NUMERIC + ("bool",):
                return "(%s * %s)" % (ln, rn)
            self.diag(node, "type-mismatch",
                      "cannot prove * operands (number*number, "
                      "string*int, or list*int)")
        if isinstance(op, ast.Div):
            if lt in NUMERIC + ("bool",) and rt in NUMERIC + ("bool",):
                # Python / is always float and raises on a zero
                # divisor; Ache float division yields inf.
                return "%s((%s) * 1.0, (%s) * 1.0)" % (
                    self.helper("div"), ln, rn)
            self.diag(node, "type-mismatch", "/ needs numbers")
        if isinstance(op, (ast.FloorDiv, ast.Mod)):
            if lt in ("int", "bool") and rt in ("int", "bool"):
                h = "floordiv" if isinstance(op, ast.FloorDiv) else "mod"
                return "%s(%s, %s)" % (self.helper(h), ln, rn)
            self.diag(node, "unsupported",
                      "float // and %% are not converted; int "
                      "operands only")
        if isinstance(op, ast.Pow):
            exp = self.const_int(node.right)
            if exp is not None and lt in NUMERIC + ("bool",):
                if exp < 0:
                    self.diag(node, "unsupported",
                              "negative exponent yields float in "
                              "Python; not converted")
                if exp == 0:
                    if self.is_pure(node.left) or left_s is not None:
                        return "1.0" if lt == "float" else "1"
                    h = "one_float" if lt == "float" else "one_int"
                    return "%s(%s)" % (self.helper(h), ln)
                if exp == 1:
                    return ln
                if exp <= 8 and lt == "float":
                    # Helper, not expansion: Python raises
                    # OverflowError when float ** overflows
                    # (1e308 ** 2), where Ache multiplication
                    # would silently yield inf; nested powers
                    # also expanded the base text exponentially.
                    return "%s(%s, %s)" % (
                        self.helper("pow_float"), ln, r)
                if exp <= 8:
                    return "%s(%s, %s)" % (
                        self.helper("pow_int"), ln, r)
                if lt in ("int", "bool"):
                    return "%s(%s, %s)" % (
                        self.helper("pow_int"), ln, r)
                self.diag(node, "unsupported",
                          "float ** with a large exponent")
            if lt in ("int", "bool") and rt in ("int", "bool"):
                return "%s(%s, %s)" % (self.helper("pow_int"), ln, rn)
            self.diag(node, "unsupported",
                      "** only for int base/exponent or a small "
                      "non-negative int literal exponent")
        if isinstance(op, (ast.LShift, ast.RShift, ast.BitAnd,
                           ast.BitOr, ast.BitXor)):
            if lt in ("int", "bool") and rt in ("int", "bool"):
                if isinstance(op, ast.LShift):
                    return "%s(%s, %s)" % (
                        self.helper("lshift"), ln, rn)
                if isinstance(op, ast.RShift):
                    return "%s(%s, %s)" % (
                        self.helper("rshift"), ln, rn)
                sym = {ast.BitAnd: "&",
                       ast.BitOr: "|", ast.BitXor: "^"}[type(op)]
                return "(%s %s %s)" % (ln, sym, rn)
            self.diag(node, "type-mismatch",
                      "bit/shift operators need int operands")
        self.diag(node, "unsupported", "unsupported operator")

    e_BinOp = binop

    def e_UnaryOp(self, node, env):
        self.check_const_range(node)
        t = self.type_hint(node.operand, env)
        if isinstance(node.op, ast.Not):
            return "(!%s)" % self.truthy(node.operand, env)
        if isinstance(node.op, ast.USub) and \
                self.const_int(node) == -2**63:
            return "(0 - 9223372036854775807 - 1)"
        v = self.expr(node.operand, env)
        if isinstance(node.op, ast.USub):
            if t == "float":
                # 0.0 - x loses the sign of zero: -(0.0) is
                # -0.0 in Python, but 0.0 - 0.0 is 0.0.
                # Multiplying by -1.0 flips the sign bit.
                return "((0.0 - 1.0) * (%s))" % v
            if t in ("int", "bool"):
                return "%s(%s)" % (self.helper("neg"),
                                   self.numeric(
                                       node.operand, env, v, t))
            self.diag(node, "type-mismatch", "unary - needs a number")
        if isinstance(node.op, ast.UAdd):
            if t in NUMERIC:
                return v
            if t == "bool":
                return self.numeric(node.operand, env, v, t)
            self.diag(node, "type-mismatch", "unary + needs a number")
        if isinstance(node.op, ast.Invert):
            if t in ("int", "bool"):
                return "(~%s)" % self.numeric(node.operand, env, v, t)
            self.diag(node, "type-mismatch", "~ needs an int")
        self.diag(node, "unsupported", "unsupported unary operator")

    def truthy(self, node, env):
        """Python truthiness -> Ache bool expression. This is the
        one context where and/or may become &&/||: the value itself
        is not observed."""
        if isinstance(node, ast.BoolOp):
            joiner = " && " if isinstance(node.op, ast.And) else " || "
            return "(" + joiner.join(
                self.truthy(v, env) for v in node.values) + ")"
        t = self.type_hint(node, env)
        v = self.expr(node, env)
        if t == "bool":
            return v
        if t == "int":
            return "(%s != 0)" % v
        if t == "float":
            return "(%s != 0.0)" % v
        if t == "string":
            return "(len(%s) != 0)" % v
        if is_list(t) or t == "keys":
            return "(len(%s) != 0)" % v
        if t == "map":
            return "(map_len(%s) != 0)" % v
        if isinstance(node, (ast.Compare,)) or \
                (isinstance(node, ast.UnaryOp) and
                 isinstance(node.op, ast.Not)):
            return v
        self.diag(node, "ambiguous-truthiness",
                  "cannot prove truthiness of this value; compare "
                  "explicitly (x != 0, len(x) > 0, ...)")

    def e_BoolOp(self, node, env):
        # As a value, Python and/or return an operand, not a bool:
        # `name or "anon"` is the string. Only an all-bool chain is
        # a bool. Otherwise build a match, which evaluates the
        # deciding operand once and the rest lazily; the deciding
        # operand is emitted in both the scrutinee and an arm, so
        # it must be pure.
        ts = [self.type_hint(v, env) for v in node.values]
        if all(t == "bool" for t in ts):
            return self.truthy(node, env)
        if len(set(ts)) != 1 or ts[0] is None or \
                ts[0] in ("map", "keys") or ts[0] in self.classes:
            self.diag(node, "ambiguous-type",
                      "and/or as a value needs operands of one "
                      "known scalar/list type; in a condition it "
                      "is always fine")
        for v in node.values[:-1]:
            if not self.is_pure(v):
                self.diag(v, "side-effect",
                          "and/or as a value would duplicate this "
                          "operand; bind it to a variable first")
        result = self.expr(node.values[-1], env)
        for v in reversed(node.values[:-1]):
            cond = self.truthy(v, env)
            val = self.expr(v, env)
            if isinstance(node.op, ast.Or):
                result = "(match %s { true => %s, false => %s })" % (
                    cond, val, result)
            else:
                result = "(match %s { true => %s, false => %s })" % (
                    cond, result, val)
        return result

    def e_IfExp(self, node, env):
        a = self.type_hint(node.body, env)
        b = self.type_hint(node.orelse, env)
        if a is None or a != b or a in ("map", "keys") or \
                a in self.classes:
            self.diag(node, "ambiguous-type",
                      "conditional expression needs branches of "
                      "one known scalar/list type")
        return "(match %s { true => %s, false => %s })" % (
            self.truthy(node.test, env),
            self.expr(node.body, env),
            self.expr(node.orelse, env))

    def compare_pair(self, node, left, op, right, env):
        lt = self.type_hint(left, env)
        rt = self.type_hint(right, env)
        if isinstance(op, (ast.In, ast.NotIn)):
            lv = self.expr(left, env)
            rv = self.expr(right, env)
            if rt == "string":
                if lt not in (None, "string"):
                    self.diag(node, "type-mismatch",
                              "'in <string>' needs a string operand")
                p = "contains(%s, %s)" % (rv, lv)
            elif rt == "map":
                if lt not in (None, "string"):
                    self.diag(node, "type-mismatch",
                              "dict keys are strings here")
                p = "map_has(%s, %s)" % (rv, lv)
            elif is_list(rt) or rt == "keys":
                et = "string" if rt == "keys" else elem_of(rt)
                if et not in ("int", "string") or \
                        lt not in (None, et):
                    self.diag(node, "type-mismatch",
                              "list membership needs a matching "
                              "int/string element type")
                p = "%s(%s, %s)" % (
                    self.helper("contains_" + et), rv, lv)
            else:
                self.diag(node, "unsupported",
                          "'in' needs a string, dict or list on "
                          "the right")
            return "(!%s)" % p if isinstance(op, ast.NotIn) else p
        if isinstance(op, (ast.Is, ast.IsNot)):
            self.diag(node, "unsupported",
                      "identity comparison (is/is not) has no Ache "
                      "equivalent; use ==")
        ops = {ast.Eq: "==", ast.NotEq: "!=", ast.Lt: "<",
               ast.LtE: "<=", ast.Gt: ">", ast.GtE: ">="}
        if type(op) not in ops:
            self.diag(node, "unsupported", "unsupported comparison")
        sym = ops[type(op)]
        lv = self.expr(left, env)
        rv = self.expr(right, env)
        if lt == "string" and rt == "string":
            if sym in ("==", "!="):
                return "(%s %s %s)" % (lv, sym, rv)
            # Ache has no string ordering; Python compares by
            # codepoint, which is UTF-8 byte order.
            return "(%s(%s, %s) %s 0)" % (
                self.helper("str_cmp"), lv, rv, sym)
        if is_list(lt) and lt == rt and sym in ("==", "!=") and \
                elem_of(lt) in ("int", "string"):
            p = "%s(%s, %s)" % (
                self.helper("list_eq_" + elem_of(lt)), lv, rv)
            return p if sym == "==" else "(!%s)" % p
        if lt in NUMERIC + ("bool",) and rt in NUMERIC + ("bool",):
            return "(%s %s %s)" % (
                self.numeric(left, env, lv, lt), sym,
                self.numeric(right, env, rv, rt))
        if lt == "bool" and rt == "bool":
            return "(%s %s %s)" % (lv, sym, rv)
        self.diag(node, "type-mismatch",
                  "cannot prove comparison operands have matching "
                  "types (mixed-type comparisons are refused, "
                  "not guessed)")

    def e_Compare(self, node, env):
        # A chained comparison reuses each middle operand; emitting
        # it twice would duplicate its side effects.
        for mid in node.comparators[:-1]:
            if not self.is_pure(mid):
                self.diag(mid, "side-effect",
                          "chained comparison would evaluate this "
                          "operand twice; bind it to a variable "
                          "first")
        parts = []
        left = node.left
        for op, right in zip(node.ops, node.comparators):
            parts.append(self.compare_pair(node, left, op, right, env))
            left = right
        return "(" + " && ".join(parts) + ")"

    def e_List(self, node, env):
        if not node.elts:
            self.diag(node, "empty-list",
                      "empty list needs an element type from context")
        t = self.type_hint(node, env)
        if not is_list(t) or elem_of(t) not in ("int", "string"):
            self.diag(node, "unsupported-type",
                      "list elements must be all int or all string "
                      "(float/bool/nested/struct lists cannot "
                      "build in Ache today)")
        vals = [self.expr(e, env) for e in node.elts]
        return "[" + ", ".join(vals) + "]"

    def e_Dict(self, node, env):
        self.diag(node, "dict-literal",
                  "dict literal handled at assignment site")

    def e_Subscript(self, node, env):
        base_t = self.type_hint(node.value, env)
        base = self.expr(node.value, env)
        sl = node.slice
        if isinstance(sl, ast.Slice):
            if sl.step is not None and self.const_int(sl.step) != 1:
                self.diag(node, "unsupported",
                          "slice step other than 1 is not converted")
            lo = self.expr(sl.lower, env) if sl.lower else "0"
            hi = self.expr(sl.upper, env) if sl.upper else "0"
            has_hi = "true" if sl.upper else "false"
            if base_t == "string":
                return "%s(%s, %s, %s, %s)" % (
                    self.helper("str_slice"), base, lo, hi, has_hi)
            if is_list(base_t) and elem_of(base_t) in ("int", "string"):
                return "%s(%s, %s, %s, %s)" % (
                    self.helper("list_slice_" + elem_of(base_t)),
                    base, lo, hi, has_hi)
            self.diag(node, "unsupported",
                      "slicing needs a string or int/string list")
        idx_t = self.type_hint(sl, env)
        idx = self.expr(sl, env)
        if base_t == "map":
            if idx_t not in (None, "string"):
                self.diag(node, "type-mismatch",
                          "dict keys are strings here")
            return "map_get(%s, %s)" % (base, idx)
        if idx_t not in (None, "int", "bool"):
            self.diag(node, "type-mismatch", "index must be int")
        idx = self.numeric(sl, env, idx, idx_t)
        if base_t == "string":
            # Codepoint indexing, negative wraps: Ache slice() is
            # bytes and traps on negative bounds.
            return "%s(%s, %s)" % (self.helper("str_at"), base, idx)
        if is_list(base_t) and elem_of(base_t) in ("int", "string"):
            return "%s(%s, %s)" % (
                self.helper("list_at_" + elem_of(base_t)), base, idx)
        if base_t == "keys":
            self.diag(node, "unsupported",
                      "dict keys view is not subscriptable; "
                      "iterate it or copy it to a list")
        self.diag(node, "ambiguous-type",
                  "cannot prove the indexed value is a string, "
                  "list, or dict")

    def e_Attribute(self, node, env):
        base_t = self.type_hint(node.value, env)
        if base_t in self.classes and \
                any(f == node.attr for f, _ in self.classes[base_t]):
            return "%s.%s" % (self.expr(node.value, env), node.attr)
        self.diag(node, "unsupported-attribute",
                  "attribute .%s is not a known struct field"
                  % node.attr)

    def str_value(self, node, env):
        """Python str(x) for a scalar, or refuse."""
        t = self.type_hint(node, env)
        v = self.expr(node, env)
        if t == "string":
            return v
        if t == "int":
            return "str(%s)" % v
        if t == "float":
            return "str_float(%s)" % v
        if t == "bool":
            return "%s(%s)" % (self.helper("bool_str"), v)
        self.diag(node, "ambiguous-type",
                  "cannot prove how to render this value as text "
                  "(int/float/str/bool only)")

    def e_JoinedStr(self, node, env):
        parts = []
        for v in node.values:
            if isinstance(v, ast.Constant):
                if v.value:
                    self.check_string_literal(node, str(v.value))
                    parts.append(ache_str(str(v.value)))
            elif isinstance(v, ast.FormattedValue):
                if v.format_spec is not None:
                    self.diag(node, "unsupported",
                              "f-string format specs unsupported")
                if v.conversion not in (-1, 115):  # none or !s
                    self.diag(node, "unsupported",
                              "f-string !r/!a conversion is not "
                              "converted (repr quoting/escaping "
                              "would be silently wrong); use !s "
                              "or plain interpolation")
                parts.append(self.str_value(v.value, env))
            else:
                self.diag(node, "unsupported", "bad f-string part")
        if not parts:
            return '""'
        return "(" + " + ".join(parts) + ")"

    def check_call_args(self, node, env, expected=None):
        for i, a in enumerate(node.args):
            t = self.type_hint(a, env)
            want = expected[i] if expected and i < len(expected) else None
            if is_list(t):
                if want == t:
                    continue
                self.diag(a, "container-boundary" if not is_list(want)
                          else "type-mismatch",
                          "list argument does not match a read-only "
                          "list[int]/list[str] parameter")
            if t in ("map", "keys"):
                self.diag(a, "container-boundary",
                          "passing a dict to a function cannot cross "
                          "an Ache function boundary in this converter")
            if is_list(want) and t is not None and t != want:
                self.diag(a, "type-mismatch",
                          "argument does not match list parameter")

    def e_Call(self, node, env):
        if node.keywords:
            self.diag(node, "unsupported",
                      "keyword arguments are not converted")
        f = node.func
        if isinstance(f, ast.Attribute):
            return self.method_call(node, f, env)
        if not isinstance(f, ast.Name):
            self.diag(node, "unsupported", "unsupported call target")
        name = f.id
        if name in env:
            self.diag(node, "shadowed-name",
                      "%r is a local variable here, not the "
                      "builtin/function of the same name" % name)
        args = node.args
        if name == "print":
            self.need(node, args, 0, 1, "print")
            if not args:
                return 'print("")'
            t = self.type_hint(args[0], env)
            if t == "string":
                return "print(%s)" % self.expr(args[0], env)
            if t == "int":
                return "print(%s)" % self.expr(args[0], env)
            # float: Ache print(float) is %g; str_float is the
            # shortest round-trip form, matching Python repr.
            # bool: Python prints True/False, Ache true/false.
            return "print(%s)" % self.str_value(args[0], env)
        if name == "len":
            self.need(node, args, 1, 1, "len")
            t = self.type_hint(args[0], env)
            v = self.expr(args[0], env)
            if t == "string":
                # Python len counts codepoints, Ache len bytes.
                return "%s(%s)" % (self.helper("cp_len"), v)
            if is_list(t) or t == "keys":
                return "len(%s)" % v
            if t == "map":
                return "map_len(%s)" % v
            self.diag(node, "ambiguous-type",
                      "cannot prove len() argument is a string, "
                      "list, or dict")
        if name == "str":
            self.need(node, args, 0, 1, "str")
            if not args:
                return '""'
            return self.str_value(args[0], env)
        if name == "int":
            self.need(node, args, 0, 2, "int")
            if not args:
                return "0"
            t = self.type_hint(args[0], env)
            v = self.expr(args[0], env)
            if len(args) == 2:
                if t != "string":
                    self.diag(node, "type-mismatch",
                              "int(x, base) needs a string x")
                bt = self.type_hint(args[1], env)
                if bt not in (None, "int"):
                    self.diag(node, "type-mismatch",
                              "int base must be int")
                return "%s(%s, %s)" % (
                    self.helper("parse_int_base"), v,
                    self.expr(args[1], env))
            if t == "string":
                return "%s(%s)" % (self.helper("parse_int"), v)
            if t == "float":
                # to_int truncates toward zero like Python;
                # floor() returns float in Ache, so a helper
                # returning floor(x) as int does not typecheck.
                return "to_int(%s)" % v
            if t == "bool":
                return "%s(%s)" % (self.helper("bool_int"), v)
            if t == "int":
                return v
            self.diag(node, "ambiguous-type",
                      "cannot prove int() argument type")
        if name == "float":
            self.need(node, args, 0, 1, "float")
            if not args:
                return "0.0"
            t = self.type_hint(args[0], env)
            v = self.expr(args[0], env)
            if t == "string":
                return "%s(%s)" % (self.helper("parse_float"), v)
            if t == "float":
                return v
            if t == "int":
                return "to_float(%s)" % v
            if t == "bool":
                return "to_float(%s(%s))" % (
                    self.helper("bool_int"), v)
            self.diag(node, "ambiguous-type",
                      "cannot prove float() argument type")
        if name == "bool":
            self.need(node, args, 0, 1, "bool")
            if not args:
                return "false"
            return self.truthy(args[0], env)
        if name == "abs":
            self.need(node, args, 1, 1, "abs")
            t = self.type_hint(args[0], env)
            if t not in NUMERIC + ("bool",):
                self.diag(node, "type-mismatch", "abs needs a number")
            if t in ("int", "bool"):
                return "%s(%s)" % (self.helper("abs_int"),
                                   self.numeric(args[0], env))
            return "abs(%s)" % self.numeric(args[0], env)
        if name in ("min", "max"):
            self.need(node, args, 2, 2, name)
            ta = self.type_hint(args[0], env)
            tb = self.type_hint(args[1], env)
            if ta == "string" and tb == "string":
                return "%s(%s, %s)" % (
                    self.helper(name + "_str"),
                    self.expr(args[0], env), self.expr(args[1], env))
            if ta == "float" and tb == "float":
                # Python min/max keep the first argument
                # unless the second compares smaller/greater,
                # so min(1.0, nan) is 1.0 and min(nan, 1.0)
                # is nan; the Ache builtin propagates NaN
                # either way. The helper compares the same
                # way Python does (signed zero included).
                return "%s(%s, %s)" % (
                    self.helper(name + "_float"),
                    self.expr(args[0], env),
                    self.expr(args[1], env))
            if ta is not None and ta == tb and ta in NUMERIC:
                return "%s(%s, %s)" % (
                    name, self.expr(args[0], env),
                    self.expr(args[1], env))
            if ta in ("int", "bool") and tb in ("int", "bool"):
                return "%s(%s, %s)" % (
                    name, self.numeric(args[0], env),
                    self.numeric(args[1], env))
            self.diag(node, "type-mismatch",
                      "%s needs two arguments of one known type "
                      "(mixed int/float would change the result "
                      "type)" % name)
        if name == "chr":
            self.need(node, args, 1, 1, "chr")
            t = self.type_hint(args[0], env)
            if t not in (None, "int"):
                self.diag(node, "type-mismatch", "chr needs an int")
            const_n = self.const_int(args[0])
            if const_n == 0:
                self.diag(node, "unsupported",
                          "chr(0) cannot be represented in an "
                          "Ache string (NUL)")
            if const_n is not None and \
                    0xD800 <= const_n <= 0xDFFF:
                self.diag(node, "unsupported",
                          "chr() of a surrogate codepoint "
                          "cannot be represented in an Ache "
                          "string")
            # Ache chr is one byte; Python chr is a codepoint.
            return "%s(%s)" % (self.helper("chr"),
                               self.expr(args[0], env))
        if name == "ord":
            self.need(node, args, 1, 1, "ord")
            t = self.type_hint(args[0], env)
            if t not in (None, "string"):
                self.diag(node, "type-mismatch", "ord needs a string")
            # byte_at would give the first UTF-8 byte, not the
            # codepoint, for any non-ASCII character.
            return "%s(%s)" % (self.helper("ord"),
                               self.expr(args[0], env))
        if name in ("sum", "sorted", "reversed", "list", "dict",
                    "set", "tuple", "range", "round", "repr",
                    "input", "open", "enumerate", "zip", "map",
                    "filter", "any", "all", "isinstance", "type"):
            self.diag(node, "unsupported",
                      "%s() is not converted; write it out "
                      "explicitly" % name)
        if name in self.classes:
            fields = self.classes[name]
            self.need(node, args, len(fields), len(fields), name)
            self.check_call_args(node, env, [t for _, t in fields])
            vals = [self.expr(a, env) for a in args]
            return "%s(%s)" % (name, ", ".join(vals))
        if name in self.functions:
            params, _ = self.functions[name]
            self.need(node, args, len(params), len(params), name)
            self.check_call_args(node, env, params)
            vals = ["[]" if isinstance(a, ast.List) and not a.elts
                    and is_list(params[i]) else self.expr(a, env)
                    for i, a in enumerate(args)]
            return "%s(%s)" % (name, ", ".join(vals))
        self.diag(node, "unknown-call",
                  "call to unknown function %r" % name)

    def range_args(self, node, args, env, what):
        """Optional start/end for find/count/startswith/... .
        Returns (start_s, end_s, has_end_s); the helper normalizes
        negative/clamped bounds in codepoint space."""
        self.need(node, args, 1, 3, what)
        for a in args[1:]:
            if self.type_hint(a, env) not in (None, "int", "bool"):
                self.diag(node, "type-mismatch",
                          "%s range bounds must be int" % what)
        start = self.expr(args[1], env) if len(args) > 1 else "0"
        end = self.expr(args[2], env) if len(args) > 2 else "0"
        return start, end, "true" if len(args) > 2 else "false"

    def method_call(self, node, f, env):
        allowed_none = self.in_stmt_call
        self.in_stmt_call = False
        self.scope_declared = set()
        self.module_declared = set()
        obj_t = self.type_hint(f.value, env)
        m = f.attr
        args = node.args
        # struct method
        if obj_t in self.classes:
            if (obj_t, m) not in self.methods:
                self.diag(node, "unsupported-method",
                          "method .%s() is not defined on %s"
                          % (m, obj_t))
            arity, _, mparams = self.method_sig[(obj_t, m)]
            self.need(node, args, arity, arity, "." + m)
            self.check_call_args(node, env, mparams)
            obj = self.expr(f.value, env)
            vals = ["[]" if isinstance(a, ast.List) and not a.elts and i < len(mparams) and is_list(mparams[i]) else self.expr(a, env) for i, a in enumerate(args)]
            return "%s(%s%s)" % (
                self.methods[(obj_t, m)], obj,
                (", " + ", ".join(vals)) if vals else "")
        if obj_t is None:
            self.diag(node, "ambiguous-method",
                      "cannot prove the receiver type of .%s(); "
                      "annotate or bind it to a typed variable" % m)
        obj = self.expr(f.value, env)
        if obj_t == "string":
            return self.str_method(node, obj, m, args, env)
        if is_list(obj_t):
            return self.list_method(node, f, obj, obj_t, m, args, env, allowed_none)
        if obj_t == "map":
            return self.map_method(node, f, obj, m, args, env)
        if obj_t == "keys":
            if m == "copy":
                self.need(node, args, 0, 0, ".copy")
                return "copy(%s)" % obj
            self.diag(node, "unsupported-method",
                      "dict keys view has no .%s() here; copy it "
                      "to a list first if you need to mutate" % m)
        self.diag(node, "unsupported-method",
                  "method .%s() on %s is not supported" % (m, obj_t))

    def str_method(self, node, obj, m, args, env):
        def arg_str(a, what):
            if isinstance(a, ast.Tuple):
                self.diag(node, "unsupported",
                          "%s with a tuple argument is not "
                          "converted" % what)
            if self.type_hint(a, env) not in (None, "string"):
                self.diag(node, "type-mismatch",
                          "%s argument must be a string" % what)
            return self.expr(a, env)

        if m in ("split", "rsplit"):
            self.need(node, args, 0, 2, "." + m)
            maxsplit = "-1"
            if len(args) == 2:
                if self.type_hint(args[1], env) not in (None, "int"):
                    self.diag(node, "type-mismatch",
                              "maxsplit must be int")
                maxsplit = self.expr(args[1], env)
            if not args or (isinstance(args[0], ast.Constant) and
                            args[0].value is None):
                return "%s(%s, %s)" % (
                    self.helper(m + "_ws"), obj, maxsplit)
            if isinstance(args[0], ast.Constant) and \
                    args[0].value == "":
                self.diag(node, "empty-separator",
                          "split with an empty separator raises "
                          "ValueError in Python")
            return "%s(%s, %s, %s)" % (
                self.helper(m), obj, arg_str(args[0], m), maxsplit)
        if m in ("strip", "lstrip", "rstrip"):
            self.need(node, args, 0, 1, "." + m)
            left = "true" if m != "rstrip" else "false"
            right = "true" if m != "lstrip" else "false"
            if not args or (isinstance(args[0], ast.Constant) and
                            args[0].value is None):
                return "%s(%s, %s, %s, true)" % (
                    self.helper("strip"), obj, left, right)
            # trim() would silently drop the chars argument.
            return "%s(%s, %s, %s, %s)" % (
                self.helper("strip_chars"), obj,
                arg_str(args[0], m), left, right)
        if m == "replace":
            self.need(node, args, 2, 3, ".replace")
            count = "-1"
            if len(args) == 3:
                if self.type_hint(args[2], env) not in (None, "int"):
                    self.diag(node, "type-mismatch",
                              "replace count must be int")
                count = self.expr(args[2], env)
            return "%s(%s, %s, %s, %s)" % (
                self.helper("replace"), obj,
                arg_str(args[0], m), arg_str(args[1], m), count)
        if m in ("find", "rfind", "count", "index",
                 "startswith", "endswith"):
            sub = arg_str(args[0], m) if args else None
            start, end, has_end = self.range_args(node, args, env, m)
            return "%s(%s, %s, %s, %s, %s)" % (
                self.helper(m), obj, sub, start, end, has_end)
        if m == "join":
            self.need(node, args, 1, 1, ".join")
            t = self.type_hint(args[0], env)
            if t not in ("list[string]", "keys"):
                self.diag(node, "type-mismatch",
                          "join needs a list of strings")
            return "join(%s, %s)" % (self.expr(args[0], env), obj)
        if m in ("upper", "lower"):
            self.need(node, args, 0, 0, "." + m)
            # Python case mapping is Unicode ('é'.upper() is
            # 'É', 'ß'.upper() is 'SS'); Ache upper/lower are
            # ASCII-only and would silently leave non-ASCII
            # unchanged. Refuse a provably non-ASCII literal
            # here; a receiver that cannot be proven ASCII
            # goes through a helper that traps on non-ASCII
            # instead of mistranslating it.
            if self.literal_non_ascii(node.func.value):
                self.diag(node, "unsupported",
                          ".%s() on a non-ASCII string is not "
                          "converted (Python case mapping is "
                          "Unicode; Ache %s is ASCII-only)"
                          % (m, m))
            return "%s(%s)" % (self.helper(m), obj)
        self.diag(node, "unsupported-method",
                  "string method .%s() is not supported" % m)

    def guard_list_mutation(self, node, name):
        if name in self.param_lists:
            self.diag(node, "list-mutation",
                      "parameter %r is a read-only list view; "
                      "Python mutation would be visible to the "
                      "caller; copy it first (ys = %s.copy())"
                      % (name, name))

    def list_method(self, node, f, obj, obj_t, m, args, env,
                    allowed_none=False):
        if m in ("append", "pop", "insert", "remove", "clear",
                 "sort", "reverse"):
            if isinstance(f.value, ast.Name):
                self.guard_list_mutation(node, f.value.id)
            if not isinstance(f.value, ast.Name):
                self.diag(node, "unsupported",
                          "mutating list method .%s() needs the "
                          "list bound to a variable" % m)
            if m in ("append", "insert", "remove", "clear",
                     "sort", "reverse") and not allowed_none:
                self.diag(node, "none-value",
                          "list.%s() returns None in Python; "
                          "use it as a statement" % m)
        et = elem_of(obj_t)
        if m == "append":
            self.need(node, args, 1, 1, ".append")
            t = self.type_hint(args[0], env)
            if t is not None and t != et:
                self.diag(node, "type-mismatch",
                          "appending %s to a list of %s" % (t, et))
            return "push(%s, %s)" % (obj, self.expr(args[0], env))
        if m == "pop":
            self.need(node, args, 0, 1, ".pop")
            if not args:
                return "pop(%s)" % obj
            self.diag(node, "unsupported",
                      "pop(index) as a value cannot mutate "
                      "through an Ache array parameter; use it "
                      "as a statement or pop() for the last item")
        if m in ("insert", "remove"):
            self.diag(node, "unsupported",
                      "list.%s() is only converted as a "
                      "statement" % m)
        if m in ("index", "count"):
            self.need(node, args, 1, 1, "." + m)
            return "%s(%s, %s)" % (
                self.helper("list_%s_%s" % (m, et)), obj,
                self.expr(args[0], env))
        if m == "clear":
            self.need(node, args, 0, 0, ".clear")
            return "clear(%s)" % obj
        if m == "sort":
            self.need(node, args, 0, 0, ".sort")
            # sort() is int arrays only; strings need sort_strings.
            return "%s(%s)" % (
                "sort" if et == "int" else "sort_strings", obj)
        if m == "reverse":
            self.need(node, args, 0, 0, ".reverse")
            return "reverse(%s)" % obj
        if m == "copy":
            self.need(node, args, 0, 0, ".copy")
            return "copy(%s)" % obj
        self.diag(node, "unsupported-method",
                  "list method .%s() is not supported" % m)

    def map_method(self, node, f, obj, m, args, env):
        if m == "get":
            self.need(node, args, 1, 2, ".get")
            if len(args) == 1:
                self.diag(node, "unsupported",
                          "dict.get(k) returns None for a missing "
                          "key, which has no Ache equivalent; "
                          "pass an explicit default")
            if self.type_hint(args[0], env) not in (None, "string"):
                self.diag(node, "type-mismatch",
                          "dict keys are strings here")
            if self.type_hint(args[1], env) not in (None, "int"):
                self.diag(node, "type-mismatch",
                          "dict values are int here, so the "
                          ".get() default must be int")
            # map_get_or takes the default as an ordinary
            # argument, so it is evaluated eagerly, in
            # receiver/key/default order, before the lookup --
            # exactly like Python. An inline match on map_has
            # would evaluate the default only on a miss,
            # dropping its side effects when the key exists.
            key = self.expr(args[0], env)
            default = self.expr(args[1], env)
            return "map_get_or(%s, %s, %s)" % (obj, key, default)
        if m == "keys":
            self.need(node, args, 0, 0, ".keys")
            if isinstance(f.value, ast.Name) and \
                    f.value.id in self.dict_order:
                # Insertion order, not map_keys' sorted order.
                return self.dict_order[f.value.id]
            self.diag(node, "dict-order",
                      "keys of a dict not bound to a variable "
                      "have no tracked insertion order")
        if m == "copy":
            self.diag(node, "unsupported",
                      "dict.copy() is only converted at an "
                      "assignment site, where its key order can "
                      "be copied too")
        self.diag(node, "unsupported-method",
                  "dict method .%s() is not supported" % m)

    # ---------- statements ----------
    def block(self, stmts, env, indent):
        lines = []
        for s in stmts:
            lines.extend(self.stmt(s, env, indent))
        return lines

    def stmt(self, node, env, indent):
        pad = "    " * indent
        m = getattr(self, "s_" + type(node).__name__, None)
        if m is None:
            self.diag(node, "unsupported",
                      "unsupported statement: %s" % type(node).__name__)
        return m(node, env, indent, pad)

    def compatible(self, old, new):
        if old is None or new is None or old == new:
            return True
        return {old, new} == {"keys", "list[string]"}

    def declare(self, name, value_node, env, pad, ann=None):
        """First assignment -> let mut with type tracking; later
        assignments must keep the same type (Ache bindings are
        typed, Python names are not)."""
        self.check_name(value_node, name)
        t = self.type_hint(value_node, env)
        old = env.get(name)
        if name in env and not self.compatible(old, t):
            self.diag(value_node, "type-change",
                      "%r changes type from %s to %s; Ache "
                      "bindings keep one type" % (name, old, t))
        first = name not in self.scope_declared
        self.scope_declared.add(name)

        def bind(var, val):
            return "%slet mut %s = %s" % (pad, var, val) if first \
                else "%s%s = %s" % (pad, var, val)

        # Dict literal: map plus its insertion-order key list.
        if isinstance(value_node, ast.Dict):
            if pad == "" and value_node.keys:
                self.diag(value_node, "dict-literal",
                          "module-level dict literal with entries "
                          "needs initialization statements Ache "
                          "top level cannot hold; start with {} "
                          "and assign entries in the main guard")
            order = self.dict_order.get(name)
            lines = []
            if order is None:
                order = self.fresh("keys")
            if order not in self.order_declared:
                self.order_declared.add(order)
                lines.append("%slet mut %s = split(\"\", \",\")"
                             % (pad, order))
            else:
                lines.append("%s%s = split(\"\", \",\")" % (pad, order))
            lines.insert(0, bind(name, "map_new()"))
            env[name] = "map"
            self.dict_order[name] = order
            self.keys_source.pop(name, None)
            for k, v in zip(value_node.keys, value_node.values):
                if k is None:
                    self.diag(value_node, "unsupported",
                              "dict unpacking")
                if self.type_hint(k, env) not in (None, "string"):
                    self.diag(k, "type-mismatch",
                              "dict keys are strings here")
                if self.type_hint(v, env) not in (None, "int"):
                    self.diag(v, "type-mismatch",
                              "dict values are int here")
                kt = self.fresh("k")
                lines.append("%slet %s = %s" % (
                    pad, kt, self.expr(k, env)))
                lines.append("%sif !map_has(%s, %s) {" % (pad, name, kt))
                lines.append("%s    push(%s, %s)" % (pad, order, kt))
                lines.append(pad + "}")
                lines.append("%smap_set(%s, %s, %s)" % (
                    pad, name, kt, self.expr(v, env)))
            return lines

        # Dict alias / copy: key order aliases / copies with it.
        src_dict = None
        is_copy = False
        if isinstance(value_node, ast.Name) and t == "map":
            src_dict = value_node.id
        if isinstance(value_node, ast.Call) and isinstance(
                value_node.func, ast.Attribute) and \
                value_node.func.attr == "copy" and \
                isinstance(value_node.func.value, ast.Name) and \
                self.type_hint(value_node.func.value, env) == "map":
            src_dict = value_node.func.value.id
            is_copy = True
            self.need(value_node, value_node.args, 0, 0, ".copy")
        if t == "map":
            if src_dict is None or src_dict not in self.dict_order:
                self.diag(value_node, "dict-order",
                          "dict value has no tracked insertion "
                          "order; bind dicts with a literal, an "
                          "alias, or .copy()")
            src_order = self.dict_order[src_dict]
            order = self.dict_order.get(name)
            lines = [bind(name, "copy(%s)" % src_dict if is_copy
                          else src_dict)]
            if order is None:
                order = self.fresh("keys")
            if order not in self.order_declared:
                self.order_declared.add(order)
                lines.append("%slet mut %s = %s" % (
                    pad, order,
                    "copy(%s)" % src_order if is_copy else src_order))
            else:
                lines.append("%s%s = %s" % (
                    pad, order,
                    "copy(%s)" % src_order if is_copy else src_order))
            env[name] = "map"
            self.dict_order[name] = order
            self.keys_source.pop(name, None)
            return lines

        # Struct alias: Python aliases, Ache copies. A fresh
        # constructor/function result has no other alias and is
        # fine; anything else would silently diverge on mutation.
        if t in self.classes and not isinstance(value_node, ast.Call):
            self.diag(value_node, "struct-alias",
                      "assigning a struct would alias in Python "
                      "but copy in Ache; construct a new %s or "
                      "copy fields explicitly" % t)

        if isinstance(value_node, ast.List) and not value_node.elts:
            seed = None
            et = None
            if isinstance(ann, ast.Subscript) and \
                    isinstance(ann.slice, ast.Name):
                et = {"int": "int", "str": "string"}.get(ann.slice.id)
                seed = {"int": "[]",
                        "string": 'split("", ",")'}.get(et or "")
            if seed is None:
                self.diag(value_node, "empty-list",
                          "empty list %r: annotate it, e.g. "
                          "%s: list[int] = []" % (name, name))
            if name in env and not self.compatible(
                    old, "list[%s]" % et):
                self.diag(value_node, "type-change",
                          "%r changes list element type" % name)
            env[name] = "list[%s]" % et
            self.keys_source.pop(name, None)
            self.dict_order.pop(name, None)
            return [bind(name, seed)]

        if isinstance(ann, ast.Name) and ann.id in SCALARS and \
                t is not None and t != SCALARS[ann.id]:
            self.diag(value_node, "type-mismatch",
                      "annotation %s does not match the value type "
                      "%s" % (ann.id, t))
        if isinstance(value_node, ast.Name) and \
                value_node.id in self.param_lists:
            if not first:
                self.guard_list_mutation(value_node, value_node.id)
            self.param_lists.add(name)
            env[name] = t
            return ["%slet %s = %s" % (pad, name, value_node.id)]
        v = self.expr(value_node, env)
        if is_list(t) and isinstance(value_node, (
                ast.Call, ast.Subscript, ast.BinOp, ast.BoolOp,
                ast.IfExp)):
            # Array results are immutable bindings in Ache;
            # copy() gives a mutable one Python lists expect.
            v = "copy(%s)" % v
        env[name] = t if t is not None else old
        if t == "keys" and isinstance(value_node, ast.Call) and \
                isinstance(value_node.func, ast.Attribute) and \
                isinstance(value_node.func.value, ast.Name):
            self.keys_source[name] = value_node.func.value.id
        elif t != "keys":
            self.keys_source.pop(name, None)
        if t != "map":
            self.dict_order.pop(name, None)
        return [bind(name, v)]

    def s_Assign(self, node, env, indent, pad):
        if len(node.targets) != 1:
            self.diag(node, "unsupported",
                      "multiple assignment targets")
        t = node.targets[0]
        if isinstance(t, ast.Name):
            return self.declare(t.id, node.value, env, pad)
        if isinstance(t, ast.Subscript):
            base_t = self.type_hint(t.value, env)
            if base_t == "keys":
                self.diag(node, "unsupported",
                          "dict keys view is read-only")
            if base_t == "string":
                self.diag(node, "unsupported",
                          "strings are immutable")
            if base_t != "map" and not (
                    is_list(base_t) and
                    elem_of(base_t) in ("int", "string")):
                self.diag(node, "ambiguous-type",
                          "cannot prove the assignment target is "
                          "a list or dict")
            # Python evaluates the value, then the target object,
            # then the index/key, each once. Bind temps in that
            # order so nothing is duplicated or reordered.
            lines = []
            val = self.expr(node.value, env)
            if not self.is_pure(node.value):
                vt = self.fresh("v")
                lines.append("%slet %s = %s" % (pad, vt, val))
                val = vt
            if base_t == "map":
                if not isinstance(t.value, ast.Name) or \
                        t.value.id not in self.dict_order:
                    self.diag(node, "dict-order",
                              "dict assignment needs a dict bound "
                              "to a variable")
                base = t.value.id
                if self.type_hint(t.slice, env) not in (None, "string"):
                    self.diag(node, "type-mismatch",
                              "dict keys are strings here")
                if self.type_hint(node.value, env) not in (None, "int"):
                    self.diag(node, "type-mismatch",
                              "dict values are int here")
                kt = self.fresh("k")
                lines.append("%slet %s = %s" % (
                    pad, kt, self.expr(t.slice, env)))
                order = self.dict_order[base]
                lines.append("%sif !map_has(%s, %s) {" % (pad, base, kt))
                lines.append("%s    push(%s, %s)" % (pad, order, kt))
                lines.append(pad + "}")
                lines.append("%smap_set(%s, %s, %s)" % (
                    pad, base, kt, val))
                return lines
            if not isinstance(t.value, ast.Name):
                self.diag(node, "unsupported",
                          "item assignment needs the list bound "
                          "to a variable")
            base = t.value.id
            self.guard_list_mutation(node, base)
            if self.type_hint(t.slice, env) not in (None, "int", "bool"):
                self.diag(node, "type-mismatch", "index must be int")
            it = self.fresh("i")
            lines.append("%slet %s = %s" % (
                pad, it, self.numeric(t.slice, env)))
            lines.append("%s%s[%s(%s, len(%s))] = %s" % (
                pad, base, self.helper("norm_index"), it, base, val))
            return lines
        if isinstance(t, ast.Attribute):
            base_t = self.type_hint(t.value, env)
            if not isinstance(t.value, ast.Name) or \
                    base_t not in self.classes:
                self.diag(node, "struct-alias",
                          "field assignment needs a struct bound "
                          "to a local variable; assigning through "
                          "a temporary would mutate a copy")
            if t.value.id in self.param_structs:
                self.diag(node, "struct-mutation",
                          "mutating struct parameter %r would be "
                          "visible to the caller in Python but "
                          "mutates a copy in Ache; return the new "
                          "value instead" % t.value.id)
            if isinstance(node.value, ast.Name):
                self.guard_list_mutation(node, node.value.id)
            if not any(f == t.attr for f, _ in self.classes[base_t]):
                self.diag(node, "unsupported-attribute",
                          "no field .%s on %s" % (t.attr, base_t))
            return ["%s%s.%s = %s" % (
                pad, t.value.id, t.attr, self.expr(node.value, env))]
        self.diag(node, "unsupported", "unsupported assignment target")

    def s_AnnAssign(self, node, env, indent, pad):
        if not isinstance(node.target, ast.Name):
            self.diag(node, "unsupported", "annotated assignment target")
        if node.value is None:
            self.diag(node, "unsupported", "bare annotation")
        return self.declare(node.target.id, node.value, env, pad,
                            ann=node.annotation)

    def s_AugAssign(self, node, env, indent, pad):
        t = node.target
        if isinstance(t, ast.Name):
            if t.id not in env:
                self.diag(node, "ambiguous-type",
                          "augmented assignment to unknown name %r"
                          % t.id)
            lt = env[t.id]
            if is_list(lt):
                self.guard_list_mutation(node, t.id)
            if is_list(lt) and isinstance(node.op, ast.Add):
                # In-place extend: aliases must see the new
                # elements, so push from a copy of the RHS
                # (xs += xs doubles the original contents).
                rt = self.type_hint(node.value, env)
                if rt != lt:
                    self.diag(node, "type-mismatch",
                              "list += needs a list of the same "
                              "element type")
                rhs = self.fresh("rhs")
                idx = self.fresh("i")
                return [
                    "%slet %s = copy(%s)" % (
                        pad, rhs, self.expr(node.value, env)),
                    "%slet mut %s = 0" % (pad, idx),
                    "%swhile %s < len(%s) {" % (pad, idx, rhs),
                    "%s    push(%s, %s[%s])" % (
                        pad, t.id, rhs, idx),
                    "%s    %s += 1" % (pad, idx),
                    pad + "}",
                ]
            if is_list(lt) or lt in ("map", "keys"):
                self.diag(node, "unsupported",
                          "in-place %s on a container is not "
                          "converted" % type(node.op).__name__)
            fake = ast.BinOp(
                left=ast.copy_location(
                    ast.Name(id=t.id, ctx=ast.Load()), t),
                op=node.op, right=node.value)
            ast.copy_location(fake, node)
            result_t = self.type_hint(fake, env)
            if not self.compatible(lt, result_t):
                self.diag(node, "type-change",
                          "%r changes type from %s to %s" %
                          (t.id, lt, result_t))
            return ["%s%s = %s" % (
                pad, t.id, self.binop(fake, env, left_s=t.id,
                                      left_t=lt))]
        if isinstance(t, ast.Subscript):
            base_t = self.type_hint(t.value, env)
            if base_t == "keys" or base_t == "string":
                self.diag(node, "unsupported",
                          "item assignment on an immutable value")
            # Target object and index are evaluated once, before
            # the RHS; bind them to temps.
            lines = []
            if base_t == "map":
                if not isinstance(t.value, ast.Name) or \
                        t.value.id not in self.dict_order:
                    self.diag(node, "dict-order",
                              "dict assignment needs a dict bound "
                              "to a variable")
                base = t.value.id
                kt = self.fresh("k")
                lines.append("%slet %s = %s" % (
                    pad, kt, self.expr(t.slice, env)))
                current = "map_get(%s, %s)" % (base, kt)
                fake = ast.BinOp(left=t, op=node.op, right=node.value)
                ast.copy_location(fake, node)
                v = self.binop(fake, env, left_s=current, left_t="int")
                lines.append("%smap_set(%s, %s, %s)" % (
                    pad, base, kt, v))
                return lines
            if is_list(base_t) and elem_of(base_t) in ("int", "string"):
                if not isinstance(t.value, ast.Name):
                    self.diag(node, "unsupported",
                              "item assignment needs the list "
                              "bound to a variable")
                base = t.value.id
                self.guard_list_mutation(node, base)
                it = self.fresh("i")
                lines.append("%slet %s = %s" % (
                    pad, it, self.numeric(t.slice, env)))
                slot = "%s[%s(%s, len(%s))]" % (
                    base, self.helper("norm_index"), it, base)
                fake = ast.BinOp(left=t, op=node.op, right=node.value)
                ast.copy_location(fake, node)
                v = self.binop(fake, env, left_s=slot,
                               left_t=elem_of(base_t))
                lines.append("%s%s = %s" % (pad, slot, v))
                return lines
            self.diag(node, "ambiguous-type",
                      "cannot prove the augmented assignment "
                      "target is a list or dict")
        if isinstance(t, ast.Attribute):
            base_t = self.type_hint(t.value, env)
            if not isinstance(t.value, ast.Name) or \
                    base_t not in self.classes:
                self.diag(node, "struct-alias",
                          "field assignment needs a struct bound "
                          "to a local variable")
            if t.value.id in self.param_structs:
                self.diag(node, "struct-mutation",
                          "mutating struct parameter %r would be "
                          "visible to the caller in Python but "
                          "mutates a copy in Ache" % t.value.id)
            field_t = self.type_hint(t, env)
            fake = ast.BinOp(left=t, op=node.op, right=node.value)
            ast.copy_location(fake, node)
            v = self.binop(fake, env,
                           left_s="%s.%s" % (t.value.id, t.attr),
                           left_t=field_t)
            return ["%s%s.%s = %s" % (pad, t.value.id, t.attr, v)]
        self.diag(node, "unsupported", "augmented assignment target")

    def s_If(self, node, env, indent, pad):
        lines = ["%sif %s {" % (pad, self.truthy(node.test, env))]
        lines += self.block(node.body, env, indent + 1)
        if node.orelse:
            if len(node.orelse) == 1 and \
                    isinstance(node.orelse[0], ast.If):
                sub = self.stmt(node.orelse[0], env, indent)
                sub[0] = pad + "} else " + sub[0].strip()
                lines += sub
                return lines
            lines.append(pad + "} else {")
            lines += self.block(node.orelse, env, indent + 1)
        lines.append(pad + "}")
        return lines

    def s_While(self, node, env, indent, pad):
        if node.orelse:
            self.diag(node, "unsupported", "while/else")
        lines = ["%swhile %s {" % (pad, self.truthy(node.test, env))]
        lines += self.block(node.body, env, indent + 1)
        lines.append(pad + "}")
        return lines

    def check_dict_mutation(self, node, body, dict_name, order_var):
        """Python raises RuntimeError if a dict changes size while
        its keys are being iterated; refuse instead of diverging.
        Value-only updates (d[k] += v) stay legal."""
        aliases = {n for n, ov in self.dict_order.items()
                   if ov == order_var}
        aliases.add(dict_name)
        for n in ast.walk(ast.Module(body=body, type_ignores=[])):
            if isinstance(n, ast.Assign):
                for t in n.targets:
                    if isinstance(t, ast.Subscript) and \
                            isinstance(t.value, ast.Name) and \
                            t.value.id in aliases:
                        self.diag(n, "mutate-during-iteration",
                                  "assigning into %r while "
                                  "iterating its keys raises "
                                  "RuntimeError in Python; collect "
                                  "the changes and apply them after "
                                  "the loop" % dict_name)
            if isinstance(n, ast.Call) and isinstance(
                    n.func, ast.Attribute) and \
                    isinstance(n.func.value, ast.Name) and \
                    n.func.value.id in aliases and \
                    n.func.attr in ("clear", "pop", "update",
                                    "setdefault"):
                self.diag(n, "mutate-during-iteration",
                          "mutating %r while iterating its keys "
                          "raises RuntimeError in Python" % dict_name)

    def s_For(self, node, env, indent, pad):
        if node.orelse:
            self.diag(node, "unsupported", "for/else")
        if not isinstance(node.target, ast.Name):
            self.diag(node, "unsupported", "tuple loop target")
        var = node.target.id
        self.check_name(node, var)
        it = node.iter
        old_var = env.get(var)
        had_var = var in env
        old_keys_src = self.keys_source.pop(var, None)

        def body_lines(var_t):
            env[var] = var_t
            had_declared = var in self.scope_declared
            self.scope_declared.add(var)
            lines = self.block(node.body, env, indent + 1)
            if not had_declared:
                self.scope_declared.discard(var)
            if had_var:
                env[var] = old_var
            else:
                env.pop(var, None)
            if old_keys_src is not None:
                self.keys_source[var] = old_keys_src
            return lines

        # range(...): bounds and step are evaluated once; the
        # counter advances before the body so continue, negative
        # steps, and assigning the loop variable all behave as in
        # Python (a plain while with the increment at the end
        # breaks all three).
        if isinstance(it, ast.Call) and isinstance(it.func, ast.Name) \
                and it.func.id == "range" and "range" not in env:
            if it.keywords:
                self.diag(node, "unsupported", "range keywords")
            self.need(node, it.args, 1, 3, "range")
            for a in it.args:
                if self.type_hint(a, env) not in (None, "int", "bool"):
                    self.diag(node, "type-mismatch",
                              "range bounds must be int")
            vals = [self.numeric(a, env) for a in it.args]
            if len(vals) == 1:
                lo, hi, step = "0", vals[0], "1"
                step_const = 1
            elif len(vals) == 2:
                lo, hi, step = vals[0], vals[1], "1"
                step_const = 1
            else:
                lo, hi, step = vals
                step_const = self.const_int(it.args[2])
            if step_const == 0:
                self.diag(node, "range-step",
                          "range step cannot be zero")
            idx = self.fresh("i")
            hi_t = self.fresh("hi")
            step_t = self.fresh("step")
            lines = ["%slet mut %s = %s" % (pad, idx, lo),
                     "%slet %s = %s" % (pad, hi_t, hi),
                     "%slet %s = %s" % (pad, step_t, step)]
            if step_const is None:
                lines += [
                    "%sif %s == 0 {" % (pad, step_t),
                    "%s    eprint(\"range step cannot be zero\")" % pad,
                    "%s    exit(1)" % pad,
                    pad + "}",
                ]
                cond = ("((%s > 0 && %s < %s) || "
                        "(%s < 0 && %s > %s))"
                        % (step_t, idx, hi_t, step_t, idx, hi_t))
            elif step_const > 0:
                cond = "(%s < %s)" % (idx, hi_t)
            else:
                cond = "(%s > %s)" % (idx, hi_t)
            lines.append("%swhile %s {" % (pad, cond))
            lines.append("%s    let mut %s = %s" % (pad, var, idx))
            if step_const == 1:
                lines.append("%s    %s += 1" % (pad, idx))
            else:
                lines.append(
                    "%s    if %s > 0 && %s > 9223372036854775807 "
                    "- %s { %s = %s } else if %s < 0 && %s < "
                    "(0 - 9223372036854775807 - 1) - %s { %s = %s "
                    "} else { %s += %s }"
                    % (pad, step_t, idx, step_t, idx, hi_t,
                       step_t, idx, step_t, idx, hi_t, idx, step_t))
            lines += body_lines("int")
            lines.append(pad + "}")
            return lines

        it_t = self.type_hint(it, env)
        # Dict / keys iteration: insertion order via the parallel
        # key list; size mutation during iteration is refused.
        dict_name = None
        order_var = None
        if it_t == "map" and isinstance(it, ast.Name):
            dict_name = it.id
            order_var = self.dict_order.get(it.id)
        elif it_t == "keys":
            if isinstance(it, ast.Name):
                dict_name = self.keys_source.get(it.id)
                order_var = it.id
            elif isinstance(it, ast.Call) and isinstance(
                    it.func, ast.Attribute) and \
                    isinstance(it.func.value, ast.Name):
                dict_name = it.func.value.id
                order_var = self.dict_order.get(dict_name)
        if it_t in ("map", "keys"):
            if order_var is None or dict_name is None:
                self.diag(node, "dict-order",
                          "iterating a dict needs it bound to a "
                          "variable so insertion order is tracked")
            self.check_dict_mutation(
                node, node.body, dict_name,
                self.dict_order.get(dict_name, order_var))
            it_t = "list[string]"
            iter_s = order_var
        elif is_list(it_t) and elem_of(it_t) in ("int", "string"):
            iter_s = self.expr(it, env)
        elif it_t == "string":
            iter_s = self.expr(it, env)
        else:
            self.diag(node, "unsupported",
                      "for loop over this iterable; use range, a "
                      "list, a string, a dict, or dict.keys()")

        # Live index iteration: Ache for-in fixes the length at
        # entry, Python list iteration sees appends/removals.
        # The counter advances before the body so continue works.
        it_v = self.fresh("it")
        idx = self.fresh("i")
        if it_t != "string" and isinstance(it, (
                ast.Call, ast.Subscript, ast.BinOp, ast.BoolOp,
                ast.IfExp)):
            iter_s = "copy(%s)" % iter_s
        mut = "" if isinstance(it, ast.Name) and \
            it.id in self.param_lists else "mut "
        lines = ["%slet %s%s = %s" % (pad, mut, it_v, iter_s),
                 "%slet mut %s = 0" % (pad, idx),
                 "%swhile %s < len(%s) {" % (pad, idx, it_v)]
        if it_t == "string":
            step_t = self.fresh("step")
            lines.append("%s    let %s = %s(%s, %s)" % (
                pad, step_t, self.helper("char_len"), it_v, idx))
            lines.append("%s    let mut %s = slice(%s, %s, %s + %s)"
                         % (pad, var, it_v, idx, idx, step_t))
            lines.append("%s    %s += %s" % (pad, idx, step_t))
            lines += body_lines("string")
        else:
            lines.append("%s    let mut %s = %s[%s]" % (
                pad, var, it_v, idx))
            lines.append("%s    %s += 1" % (pad, idx))
            lines += body_lines(elem_of(it_t))
        lines.append(pad + "}")
        return lines

    def s_Return(self, node, env, indent, pad):
        if node.value is None:
            return [pad + "return"]
        t = self.type_hint(node.value, env)
        if is_list(t) or t in ("map", "keys"):
            self.diag(node, "container-boundary",
                      "returning a list/dict cannot cross an "
                      "Ache function boundary in this converter")
        if t in self.classes and isinstance(node.value, ast.Name) \
                and node.value.id in self.param_structs:
            self.diag(node, "struct-alias",
                      "returning struct parameter %r would alias "
                      "the caller's object in Python but copy in "
                      "Ache" % node.value.id)
        if t in self.classes and not isinstance(
                node.value, (ast.Call, ast.Name)):
            self.diag(node, "struct-alias",
                      "returning a struct from here would alias "
                      "in Python but copy in Ache")
        return ["%sreturn %s" % (pad, self.expr(node.value, env))]

    def s_Expr(self, node, env, indent, pad):
        if isinstance(node.value, ast.Constant) and \
                isinstance(node.value.value, str):
            return []  # docstring
        v = node.value
        # insert/remove/pop(index) mutate the caller's list;
        # Ache array parameters are immutable, so these inline
        # at the statement site instead of using a helper.
        if isinstance(v, ast.Call) and isinstance(
                v.func, ast.Attribute) and isinstance(
                v.func.value, ast.Name):
            obj_t = self.type_hint(v.func.value, env)
            m = v.func.attr
            obj = v.func.value.id
            if is_list(obj_t) and m in ("insert", "remove", "pop"):
                self.guard_list_mutation(v, obj)
            if is_list(obj_t) and m == "insert":
                self.need(v, v.args, 2, 2, ".insert")
                idx = self.fresh("i")
                return [
                    "%slet mut %s = %s" % (
                        pad, idx, self.numeric(v.args[0], env)),
                    "%sif %s < 0 {" % (pad, idx),
                    "%s    %s += len(%s)" % (pad, idx, obj),
                    "%s    if %s < 0 {" % (pad, idx),
                    "%s        %s = 0" % (pad, idx),
                    pad + "    }",
                    pad + "}",
                    "%sif %s > len(%s) {" % (pad, idx, obj),
                    "%s    %s = len(%s)" % (pad, idx, obj),
                    pad + "}",
                    "%sinsert(%s, %s, %s)" % (
                        pad, obj, idx, self.expr(v.args[1], env)),
                ]
            if is_list(obj_t) and m == "remove":
                self.need(v, v.args, 1, 1, ".remove")
                idx = self.fresh("i")
                found = self.fresh("found")
                val = self.fresh("v")
                return [
                    "%slet %s = %s" % (
                        pad, val, self.expr(v.args[0], env)),
                    "%slet mut %s = 0" % (pad, idx),
                    "%slet mut %s = false" % (pad, found),
                    "%swhile %s < len(%s) {" % (pad, idx, obj),
                    "%s    if %s[%s] == %s {" % (pad, obj, idx, val),
                    "%s        remove_at(%s, %s)" % (pad, obj, idx),
                    "%s        %s = true" % (pad, found),
                    "%s        break" % pad,
                    pad + "    }",
                    "%s    %s += 1" % (pad, idx),
                    pad + "}",
                    "%sif !%s {" % (pad, found),
                    "%s    eprint(\"list.remove(x): x not in "
                    "list\")" % pad,
                    "%s    exit(1)" % pad,
                    pad + "}",
                ]
            if is_list(obj_t) and m == "pop" and len(v.args) == 1:
                idx = self.fresh("i")
                return [
                    "%slet %s = %s(%s, len(%s))" % (
                        pad, idx, self.helper("norm_index"),
                        self.numeric(v.args[0], env), obj),
                    "%sif %s < 0 || %s >= len(%s) {" % (
                        pad, idx, idx, obj),
                    "%s    eprint(\"pop index out of range\")" % pad,
                    "%s    exit(1)" % pad,
                    pad + "}",
                    "%sremove_at(%s, %s)" % (pad, obj, idx),
                ]
        self.in_stmt_call = isinstance(v, ast.Call)
        try:
            return [pad + self.expr(v, env)]
        finally:
            self.in_stmt_call = False
        self.scope_declared = set()
        self.module_declared = set()

    def s_Break(self, node, env, indent, pad):
        return [pad + "break"]

    def s_Continue(self, node, env, indent, pad):
        return [pad + "continue"]

    def s_Pass(self, node, env, indent, pad):
        return []

    # ---------- top level ----------
    def assigned_names(self, fn):
        names = set()
        for n in ast.walk(fn):
            if isinstance(n, ast.Assign):
                for t in n.targets:
                    if isinstance(t, ast.Name):
                        names.add(t.id)
            elif isinstance(n, (ast.AnnAssign, ast.AugAssign)):
                if isinstance(n.target, ast.Name):
                    names.add(n.target.id)
            elif isinstance(n, ast.For):
                if isinstance(n.target, ast.Name):
                    names.add(n.target.id)
        return names

    def convert_function(self, fn, self_type=None, out_name=None):
        if fn.decorator_list:
            self.diag(fn, "unsupported", "decorators")
        args = fn.args
        if args.vararg or args.kwarg or args.kwonlyargs or \
                args.posonlyargs:
            self.diag(fn, "unsupported",
                      "*args/**kwargs/keyword-only/positional-only")
        params = list(args.args)
        defaults = [None] * (len(params) - len(args.defaults)) + \
            list(args.defaults)
        # Globals are readable unless the function assigns the name
        # (then Python makes it a local throughout).
        assigned = self.assigned_names(fn)
        env = {k: v for k, v in self.module_env.items()
               if k not in assigned}
        saved_declared = self.scope_declared
        self.scope_declared = {a.arg for a in params}
        saved_order = self.dict_order
        saved_keys = self.keys_source
        saved_params = self.param_structs
        saved_lists = self.param_lists
        saved_self = self.self_type
        self.dict_order = {k: v for k, v in self.module_order.items()
                           if k not in assigned}
        self.keys_source = {}
        self.param_structs = set()
        self.param_lists = set()
        self.self_type = self_type
        try:
            sig = []
            start = 0
            if self_type is not None:
                if not params or params[0].arg != "self":
                    self.diag(fn, "unsupported", "method without self")
                if params[0].annotation is not None:
                    # The self annotation is evaluated when the
                    # class body runs but never emitted, so it
                    # must not hide a NameError or side effect.
                    bound = self.shadowed_before_current()
                    self.check_evaluated_annotation(
                        fn, params[0].annotation, bound,
                        shadowed=bound)
                env["self"] = self_type
                self.param_structs.add("self")
                sig.append("self: %s" % self_type)
                start = 1
            ptypes = []
            for arg, default in zip(params[start:], defaults[start:]):
                self.check_name(fn, arg.arg)
                if default is not None and not isinstance(
                        default, ast.Constant):
                    self.diag(fn, "unsupported",
                              "non-constant default")
                t = self.infer_param(fn, arg, default)
                env[arg.arg] = t
                if t in self.classes:
                    self.param_structs.add(arg.arg)
                if is_list(t):
                    self.param_lists.add(arg.arg)
                    if arg.arg in assigned:
                        self.diag(fn, "list-mutation",
                                  "read-only list parameter %r "
                                  "cannot be reassigned" % arg.arg)
                ptypes.append(t)
                sig.append("%s: %s" % (arg.arg,
                           "[%s]" % elem_of(t) if is_list(t) else t))
            if any(d is not None for d in defaults[start:]):
                self.diag(fn, "unsupported",
                          "default parameter values; pass explicitly")
            ret = self.infer_return(fn, env)
            name = out_name or fn.name
            self.check_name(fn, name)
            if name.startswith("__py_"):
                self.diag(fn, "reserved-name",
                          "names starting with __py_ are reserved")
            self.functions[name] = (ptypes, ret)
            if self_type is not None:
                self.method_sig[(self_type, fn.name)] = \
                    (len(ptypes), ret, ptypes)
            header = "fn %s(%s)%s {" % (
                name, ", ".join(sig), (" -> " + ret) if ret else "")
            # Ache parameters are immutable; shadow any parameter
            # the body reassigns with a mutable copy of itself.
            param_names = [a.arg for a in params[start:]]
            shadow = ["    let mut %s = %s" % (a, a)
                      for a in param_names if a in assigned]
            body = shadow + self.block(fn.body, env, 1)
            if ret and not any(isinstance(n, ast.Return)
                               for n in ast.walk(fn)):
                self.diag(fn, "missing-return", "no return statement")
            return [header] + body + ["}", ""]
        finally:
            self.scope_declared = saved_declared
            self.dict_order = saved_order
            self.keys_source = saved_keys
            self.param_structs = saved_params
            self.param_lists = saved_lists
            self.self_type = saved_self

    def convert_class(self, node):
        self.check_name(node, node.name)
        if node.bases or node.keywords or node.decorator_list:
            self.diag(node, "unsupported",
                      "class inheritance/decorators unsupported")
        init = None
        methods = []
        seen_methods = set()
        for item in node.body:
            if isinstance(item, ast.FunctionDef):
                if item.name in seen_methods:
                    self.diag(item, "unsupported",
                              "method %r is defined twice in "
                              "class %s; Python keeps the second "
                              "but the converted program would "
                              "define it twice"
                              % (item.name, node.name))
                seen_methods.add(item.name)
                if item.name == "__init__":
                    init = item
                elif item.name.startswith("__"):
                    self.diag(item, "unsupported",
                              "dunder method %s" % item.name)
                else:
                    methods.append(item)
            elif isinstance(item, ast.Expr) and isinstance(
                    item.value, ast.Constant):
                continue
            else:
                self.diag(item, "unsupported",
                          "class body item: %s" % type(item).__name__)
        if init is None:
            self.diag(node, "unsupported",
                      "class without __init__; fields unknown")
        # The __init__ signature is evaluated when the class
        # body runs but discarded by the struct conversion, so
        # refuse everything conversion would silently drop,
        # exactly as convert_function does for other callables:
        # decorators, exotic parameters, defaults (missing names
        # and side effects included), and annotations that are
        # not provably safe to evaluate.
        if init.decorator_list:
            self.diag(init, "unsupported", "decorators")
        iargs = init.args
        if iargs.vararg or iargs.kwarg or iargs.kwonlyargs or \
                iargs.posonlyargs:
            self.diag(init, "unsupported",
                      "*args/**kwargs/keyword-only/positional-only")
        if iargs.defaults:
            self.diag(init, "unsupported",
                      "default parameter values; pass explicitly")
        if not iargs.args or iargs.args[0].arg != "self":
            self.diag(init, "unsupported", "__init__ without self")
        known = self.shadowed_before_current()
        shadowed = known
        if iargs.args[0].annotation is not None:
            self.check_evaluated_annotation(
                init, iargs.args[0].annotation, known,
                shadowed=shadowed)
        if init.returns is not None:
            self.check_evaluated_annotation(
                init, init.returns, known, shadowed=shadowed)
        for a in iargs.args[1:]:
            if a.annotation is not None:
                # Validated even when the parameter turns out
                # to be unused; field extraction re-derives the
                # type for parameters that become fields.
                self.ann_type(init, a.annotation)
        fields = []
        field_sources = []
        for s in init.body:
            if isinstance(s, ast.Assign) and len(s.targets) == 1 and \
                    isinstance(s.targets[0], ast.Attribute) and \
                    isinstance(s.targets[0].value, ast.Name) and \
                    s.targets[0].value.id == "self":
                fname = s.targets[0].attr
                if any(f == fname for f, _ in fields):
                    self.diag(s, "unsupported",
                              "field %r assigned twice in __init__"
                              % fname)
                ftype = None
                source = None
                if isinstance(s.value, ast.Name):
                    for a in init.args.args[1:]:
                        if a.arg == s.value.id:
                            source = a.arg
                            ftype = self.ann_type(init, a.annotation)
                field_sources.append(source)
                if ftype is None:
                    ftype = self.literal_type(s.value)
                if ftype is None or ftype in self.classes:
                    self.diag(s, "ambiguous-type",
                              "cannot infer a scalar type for "
                              "field %r; annotate the __init__ "
                              "parameter (struct fields would "
                              "alias in Python but copy in Ache)"
                              % fname)
                fields.append((fname, ftype))
            elif isinstance(s, ast.Expr) and isinstance(
                    s.value, ast.Constant):
                continue
            else:
                self.diag(s, "unsupported",
                          "__init__ may only assign self.field = param")
        # The Ache struct constructor takes the fields in
        # assignment order, so the parameters must fill them
        # one-to-one in that order. An unused, repeated,
        # reordered, or literal-filled parameter would change
        # the constructor's arity or argument order silently.
        if field_sources != [a.arg for a in iargs.args[1:]]:
            self.diag(init, "unsupported",
                      "__init__ parameters must assign the fields "
                      "one-to-one in order; unused, repeated, "
                      "reordered, or literal-filled parameters "
                      "would change the constructor's arity or "
                      "argument order")
        self.classes[node.name] = fields
        for m in methods:
            self.methods[(node.name, m.name)] = \
                "%s_%s" % (node.name, m.name)
            self.method_sig.setdefault(
                (node.name, m.name),
                (len(m.args.args) - 1,
                 self.ann_type(m, m.returns),
                 [self.ann_type(m, a.annotation, allow_list=True)
                  for a in m.args.args[1:]]))
        lines = ["struct %s {" % node.name]
        for i, (fname, ftype) in enumerate(fields):
            comma = "," if i < len(fields) - 1 else ""
            lines.append("    %s: %s%s" % (fname, ftype, comma))
        lines += ["}", ""]
        for m in methods:
            out_name = "%s_%s" % (node.name, m.name)
            self.methods[(node.name, m.name)] = out_name
            lines += self.convert_function(
                m, self_type=node.name, out_name=out_name)
        return lines

    HELPERS = {
        "trap": [
            "fn __py_trap(msg: string) {",
            "    eprint(msg)",
            "    exit(1)",
            "}",
            "",
        ],
        "add": [
            "fn __py_add(a: int, b: int) -> int {",
            "    if (b > 0) && (a > 9223372036854775807 - b) {",
            "        __py_trap(\"integer overflow\")",
            "    }",
            "    if (b < 0) && (a < (0 - 9223372036854775807 - 1) - b) {",
            "        __py_trap(\"integer overflow\")",
            "    }",
            "    return a + b",
            "}",
            "",
        ],
        "sub": [
            "fn __py_sub(a: int, b: int) -> int {",
            "    if (b < 0) && (a > 9223372036854775807 + b) {",
            "        __py_trap(\"integer overflow\")",
            "    }",
            "    if (b > 0) && (a < (0 - 9223372036854775807 - 1) + b) {",
            "        __py_trap(\"integer overflow\")",
            "    }",
            "    return a - b",
            "}",
            "",
        ],
        "mul": [
            "fn __py_mul(a: int, b: int) -> int {",
            "    if (a == 0) || (b == 0) {",
            "        return 0",
            "    }",
            "    if (a == (0 - 9223372036854775807 - 1)) && (b == (0 - 1)) {",
            "        __py_trap(\"integer overflow\")",
            "    }",
            "    if (b == (0 - 9223372036854775807 - 1)) && (a == (0 - 1)) {",
            "        __py_trap(\"integer overflow\")",
            "    }",
            "    let r = a * b",
            "    if r / a != b {",
            "        __py_trap(\"integer overflow\")",
            "    }",
            "    return r",
            "}",
            "",
        ],
        "neg": [
            "fn __py_neg(a: int) -> int {",
            "    if a == (0 - 9223372036854775807 - 1) {",
            "        __py_trap(\"integer overflow\")",
            "    }",
            "    return 0 - a",
            "}",
            "",
        ],
        "abs_int": [
            "fn __py_abs_int(a: int) -> int {",
            "    if a == (0 - 9223372036854775807 - 1) {",
            "        __py_trap(\"integer overflow\")",
            "    }",
            "    if a < 0 {",
            "        return 0 - a",
            "    }",
            "    return a",
            "}",
            "",
        ],
        "lshift": [
            "fn __py_lshift(a: int, b: int) -> int {",
            "    if b < 0 {",
            "        __py_trap(\"negative shift count\")",
            "    }",
            "    if a == 0 {",
            "        return 0",
            "    }",
            "    if b >= 64 {",
            "        __py_trap(\"integer overflow\")",
            "    }",
            "    let r = a << b",
            "    if (r >> b) != a {",
            "        __py_trap(\"integer overflow\")",
            "    }",
            "    return r",
            "}",
            "",
        ],
        "rshift": [
            "fn __py_rshift(a: int, b: int) -> int {",
            "    if b < 0 {",
            "        __py_trap(\"negative shift count\")",
            "    }",
            "    if b >= 63 {",
            "        if a < 0 {",
            "            return 0 - 1",
            "        }",
            "        return 0",
            "    }",
            "    return a >> b",
            "}",
            "",
        ],
        "floordiv": [
            "fn __py_floordiv(a: int, b: int) -> int {",
            "    if (a == (0 - 9223372036854775807 - 1)) && (b == (0 - 1)) {",
            "        __py_trap(\"integer overflow\")",
            "    }",
            "    let q = a / b",
            "    if (a % b != 0) && ((a < 0) != (b < 0)) {",
            "        return q - 1",
            "    }",
            "    return q",
            "}",
            "",
        ],
        "mod": [
            "fn __py_mod(a: int, b: int) -> int {",
            "    if (a == (0 - 9223372036854775807 - 1)) && (b == (0 - 1)) {",
            "        return 0",
            "    }",
            "    let r = a % b",
            "    if (r != 0) && ((r < 0) != (b < 0)) {",
            "        return r + b",
            "    }",
            "    return r",
            "}",
            "",
        ],
        "div": [
            "fn __py_div(a: float, b: float) -> float {",
            "    if b == 0.0 {",
            "        __py_trap(\"division by zero\")",
            "    }",
            "    return a / b",
            "}",
            "",
        ],
        "bool_str": [
            "fn __py_bool_str(b: bool) -> string {",
            "    if b {",
            "        return \"True\"",
            "    }",
            "    return \"False\"",
            "}",
            "",
        ],
        "bool_int": [
            "fn __py_bool_int(b: bool) -> int {",
            "    if b {",
            "        return 1",
            "    }",
            "    return 0",
            "}",
            "",
        ],
        "upper": [
            "fn __py_upper(s: string) -> string {",
            "    let mut i = 0",
            "    while i < len(s) {",
            "        if byte_at(s, i) >= 128 {",
            "            __py_trap(\"str.upper() on a non-ASCII "
            "string is not converted (Python case mapping "
            "is Unicode; Ache upper is ASCII-only)\")",
            "        }",
            "        i += 1",
            "    }",
            "    return upper(s)",
            "}",
            "",
        ],
        "lower": [
            "fn __py_lower(s: string) -> string {",
            "    let mut i = 0",
            "    while i < len(s) {",
            "        if byte_at(s, i) >= 128 {",
            "            __py_trap(\"str.lower() on a non-ASCII "
            "string is not converted (Python case mapping "
            "is Unicode; Ache lower is ASCII-only)\")",
            "        }",
            "        i += 1",
            "    }",
            "    return lower(s)",
            "}",
            "",
        ],
        "one_int": [
            "fn __py_one_int(x: int) -> int {",
            "    return 1",
            "}",
            "",
        ],
        "one_float": [
            "fn __py_one_float(x: float) -> float {",
            "    return 1.0",
            "}",
            "",
        ],
        "pow_float": [
            "fn __py_pow_float(base: float, exp: int) -> float {",
            "    let mut r = 1.0",
            "    let mut i = 0",
            "    while i < exp {",
            "        r = r * base",
            "        i += 1",
            "    }",
            "    if is_inf(r) && is_finite(base) {",
            "        __py_trap(\"float power overflow "
            "(Python OverflowError)\")",
            "    }",
            "    return r",
            "}",
            "",
        ],
        "pow_int": [
            "fn __py_pow_int(base: int, exp: int) -> int {",
            "    if exp < 0 {",
            "        __py_trap(\"negative exponent\")",
            "    }",
            "    let mut r = 1",
            "    let mut e = exp",
            "    let mut b = base",
            "    while e > 0 {",
            "        if e % 2 == 1 {",
            "            r = __py_mul(r, b)",
            "        }",
            "        e = e / 2",
            "        if e > 0 {",
            "            b = __py_mul(b, b)",
            "        }",
            "    }",
            "    return r",
            "}",
            "",
        ],
        "char_len": [
            "fn __py_char_len(s: string, i: int) -> int {",
            "    let b = byte_at(s, i)",
            "    if b < 192 {",
            "        return 1",
            "    }",
            "    if b < 224 {",
            "        return 2",
            "    }",
            "    if b < 240 {",
            "        return 3",
            "    }",
            "    return 4",
            "}",
            "",
        ],
        "cp_len": [
            "fn __py_cp_len(s: string) -> int {",
            "    let mut n = 0",
            "    let mut i = 0",
            "    while i < len(s) {",
            "        let b = byte_at(s, i)",
            "        if b < 128 || b >= 192 {",
            "            n += 1",
            "        }",
            "        i += 1",
            "    }",
            "    return n",
            "}",
            "",
        ],
        "cp_prefix": [
            "fn __py_cp_prefix(s: string, pos: int) -> int {",
            "    let mut n = 0",
            "    let mut i = 0",
            "    while i < pos {",
            "        let b = byte_at(s, i)",
            "        if b < 128 || b >= 192 {",
            "            n += 1",
            "        }",
            "        i += 1",
            "    }",
            "    return n",
            "}",
            "",
        ],
        "cp_to_byte": [
            "fn __py_cp_to_byte(s: string, cp: int) -> int {",
            "    let mut i = 0",
            "    let mut n = 0",
            "    while n < cp {",
            "        i += __py_char_len(s, i)",
            "        n += 1",
            "    }",
            "    return i",
            "}",
            "",
        ],
        "ord": [
            "fn __py_ord(s: string) -> int {",
            "    if len(s) == 0 {",
            "        __py_trap(\"ord() expected a character\")",
            "    }",
            "    let n = __py_char_len(s, 0)",
            "    if len(s) != n {",
            "        __py_trap(\"ord() expected a single character\")",
            "    }",
            "    let b0 = byte_at(s, 0)",
            "    if n == 1 {",
            "        return b0",
            "    }",
            "    let mut cp = b0 & 31",
            "    if n == 3 {",
            "        cp = b0 & 15",
            "    }",
            "    if n == 4 {",
            "        cp = b0 & 7",
            "    }",
            "    let mut i = 1",
            "    while i < n {",
            "        let b = byte_at(s, i)",
            "        if (b & 192) != 128 {",
            "            __py_trap(\"ord() invalid utf-8\")",
            "        }",
            "        cp = (cp << 6) | (b & 63)",
            "        i += 1",
            "    }",
            "    if cp > 1114111 || (cp >= 55296 && cp <= 57343) {",
            "        __py_trap(\"ord() invalid codepoint\")",
            "    }",
            "    return cp",
            "}",
            "",
        ],
        "chr": [
            "fn __py_chr(n: int) -> string {",
            # 0 and surrogates are valid Python chr() results
            # that an Ache string cannot hold; say so instead
            # of claiming the argument is out of range.
            "    if n == 0 {",
            "        __py_trap(\"chr(0) cannot be represented "
            "in an Ache string (NUL)\")",
            "    }",
            "    if n >= 55296 && n <= 57343 {",
            "        __py_trap(\"chr() of a surrogate codepoint "
            "cannot be represented in an Ache string\")",
            "    }",
            "    if n < 0 || n > 1114111 {",
            "        __py_trap(\"chr() arg not in "
            "range(0x110000)\")",
            "    }",
            "    if n < 128 {",
            "        return chr(n)",
            "    }",
            "    if n < 2048 {",
            "        return chr(192 | (n >> 6)) + "
            "chr(128 | (n & 63))",
            "    }",
            "    if n < 65536 {",
            "        return chr(224 | (n >> 12)) + "
            "chr(128 | ((n >> 6) & 63)) + chr(128 | (n & 63))",
            "    }",
            "    return chr(240 | (n >> 18)) + "
            "chr(128 | ((n >> 12) & 63)) + "
            "chr(128 | ((n >> 6) & 63)) + chr(128 | (n & 63))",
            "}",
            "",
        ],
        "str_at": [
            "fn __py_str_at(s: string, i: int) -> string {",
            "    let n = __py_cp_len(s)",
            "    let mut idx = i",
            "    if idx < 0 {",
            "        idx += n",
            "    }",
            "    if idx < 0 || idx >= n {",
            "        __py_trap(\"string index out of range\")",
            "    }",
            "    let pos = __py_cp_to_byte(s, idx)",
            "    return slice(s, pos, pos + __py_char_len(s, pos))",
            "}",
            "",
        ],
        "slice_bound": [
            "fn __py_slice_bound(i: int, n: int) -> int {",
            "    let mut v = i",
            "    if v < 0 {",
            "        v += n",
            "        if v < 0 {",
            "            return 0",
            "        }",
            "    }",
            "    if v > n {",
            "        return n",
            "    }",
            "    return v",
            "}",
            "",
        ],
        "str_slice": [
            "fn __py_str_slice(s: string, lo: int, hi: int, "
            "has_hi: bool) -> string {",
            "    let n = __py_cp_len(s)",
            "    let a = __py_slice_bound(lo, n)",
            "    let mut b = n",
            "    if has_hi {",
            "        b = __py_slice_bound(hi, n)",
            "    }",
            "    if b < a {",
            "        b = a",
            "    }",
            "    return slice(s, __py_cp_to_byte(s, a), "
            "__py_cp_to_byte(s, b))",
            "}",
            "",
        ],
        "norm_index": [
            "fn __py_norm_index(i: int, n: int) -> int {",
            "    if i < 0 {",
            "        return i + n",
            "    }",
            "    return i",
            "}",
            "",
        ],
        "range_norm": [
            "fn __py_range_lo(start: int, n: int) -> int {",
            "    let mut v = start",
            "    if v < 0 {",
            "        v += n",
            "        if v < 0 {",
            "            return 0",
            "        }",
            "    }",
            "    return v",
            "}",
            "",
            "fn __py_range_hi(end: int, n: int, has_end: bool) "
            "-> int {",
            "    if !has_end {",
            "        return n",
            "    }",
            "    let mut v = end",
            "    if v < 0 {",
            "        v += n",
            "        if v < 0 {",
            "            return 0",
            "        }",
            "    }",
            "    if v > n {",
            "        return n",
            "    }",
            "    return v",
            "}",
            "",
        ],
        "find": [
            "fn __py_find(s: string, sub: string, start: int, "
            "end: int, has_end: bool) -> int {",
            "    let n = __py_cp_len(s)",
            "    let a = __py_range_lo(start, n)",
            "    let b = __py_range_hi(end, n, has_end)",
            "    if a > n || b < a {",
            "        return 0 - 1",
            "    }",
            "    let seg = slice(s, __py_cp_to_byte(s, a), "
            "__py_cp_to_byte(s, b))",
            "    let hit = index_of(seg, sub)",
            "    if hit < 0 {",
            "        return 0 - 1",
            "    }",
            "    return a + __py_cp_prefix(seg, hit)",
            "}",
            "",
        ],
        "rfind": [
            "fn __py_rfind(s: string, sub: string, start: int, "
            "end: int, has_end: bool) -> int {",
            "    let n = __py_cp_len(s)",
            "    let a = __py_range_lo(start, n)",
            "    let b = __py_range_hi(end, n, has_end)",
            "    if a > n || b < a {",
            "        return 0 - 1",
            "    }",
            "    let seg = slice(s, __py_cp_to_byte(s, a), "
            "__py_cp_to_byte(s, b))",
            "    let hit = last_index_of(seg, sub)",
            "    if hit < 0 {",
            "        return 0 - 1",
            "    }",
            "    return a + __py_cp_prefix(seg, hit)",
            "}",
            "",
        ],
        "index": [
            "fn __py_index(s: string, sub: string, start: int, "
            "end: int, has_end: bool) -> int {",
            "    let r = __py_find(s, sub, start, end, has_end)",
            "    if r < 0 {",
            "        __py_trap(\"substring not found\")",
            "    }",
            "    return r",
            "}",
            "",
        ],
        "count": [
            "fn __py_count(s: string, sub: string, start: int, "
            "end: int, has_end: bool) -> int {",
            "    let n = __py_cp_len(s)",
            "    let a = __py_range_lo(start, n)",
            "    let b = __py_range_hi(end, n, has_end)",
            "    if a > n || b < a {",
            "        return 0",
            "    }",
            "    let seg = slice(s, __py_cp_to_byte(s, a), "
            "__py_cp_to_byte(s, b))",
            "    if len(sub) == 0 {",
            "        return __py_cp_len(seg) + 1",
            "    }",
            "    return count(seg, sub)",
            "}",
            "",
        ],
        "startswith": [
            "fn __py_startswith(s: string, p: string, start: int, "
            "end: int, has_end: bool) -> bool {",
            "    let n = __py_cp_len(s)",
            "    let a = __py_range_lo(start, n)",
            "    let b = __py_range_hi(end, n, has_end)",
            "    if a > n || b < a {",
            "        return false",
            "    }",
            "    let seg = slice(s, __py_cp_to_byte(s, a), "
            "__py_cp_to_byte(s, b))",
            "    return starts_with(seg, p)",
            "}",
            "",
        ],
        "endswith": [
            "fn __py_endswith(s: string, p: string, start: int, "
            "end: int, has_end: bool) -> bool {",
            "    let n = __py_cp_len(s)",
            "    let a = __py_range_lo(start, n)",
            "    let b = __py_range_hi(end, n, has_end)",
            "    if a > n || b < a {",
            "        return false",
            "    }",
            "    let seg = slice(s, __py_cp_to_byte(s, a), "
            "__py_cp_to_byte(s, b))",
            "    return ends_with(seg, p)",
            "}",
            "",
        ],
        "replace": [
            "fn __py_replace(s: string, pat: string, "
            "repl: string, cnt: int) -> string {",
            "    if cnt == 0 {",
            "        return s",
            "    }",
            "    let mut out = \"\"",
            "    if len(pat) == 0 {",
            "        let mut done = 0",
            "        let mut i = 0",
            "        while i <= len(s) {",
            "            let boundary = i == 0 || i == len(s) || "
            "byte_at(s, i) < 128 || byte_at(s, i) >= 192",
            "            if boundary && (cnt < 0 || done < cnt) {",
            "                out += repl",
            "                done += 1",
            "            }",
            "            if i < len(s) {",
            "                out += slice(s, i, i + 1)",
            "            }",
            "            i += 1",
            "        }",
            "        return out",
            "    }",
            "    let mut pos = 0",
            "    let mut done = 0",
            "    while cnt < 0 || done < cnt {",
            "        let hit = index_of_from(s, pat, pos)",
            "        if hit < 0 {",
            "            break",
            "        }",
            "        out += slice(s, pos, hit)",
            "        out += repl",
            "        pos = hit + len(pat)",
            "        done += 1",
            "    }",
            "    out += slice(s, pos, len(s))",
            "    return out",
            "}",
            "",
        ],
        "split": [
            "fn __py_split(s: string, sep: string, "
            "maxsplit: int) -> [string] {",
            "    if len(sep) == 0 {",
            "        __py_trap(\"empty separator\")",
            "    }",
            "    let mut out = split(\"\", \",\")",
            "    if maxsplit == 0 {",
            "        push(out, s)",
            "        return out",
            "    }",
            "    let mut pos = 0",
            "    let mut done = 0",
            "    while maxsplit < 0 || done < maxsplit {",
            "        let hit = index_of_from(s, sep, pos)",
            "        if hit < 0 {",
            "            break",
            "        }",
            "        push(out, slice(s, pos, hit))",
            "        pos = hit + len(sep)",
            "        done += 1",
            "    }",
            "    push(out, slice(s, pos, len(s)))",
            "    return out",
            "}",
            "",
        ],
        "rsplit": [
            "fn __py_rsplit(s: string, sep: string, "
            "maxsplit: int) -> [string] {",
            "    if len(sep) == 0 {",
            "        __py_trap(\"empty separator\")",
            "    }",
            "    let mut out = split(\"\", \",\")",
            "    if maxsplit == 0 {",
            "        push(out, s)",
            "        return out",
            "    }",
            "    let mut end = len(s)",
            "    let mut done = 0",
            "    while maxsplit < 0 || done < maxsplit {",
            "        let hit = last_index_of(slice(s, 0, end), sep)",
            "        if hit < 0 {",
            "            break",
            "        }",
            "        push(out, slice(s, hit + len(sep), end))",
            "        end = hit",
            "        done += 1",
            "    }",
            "    push(out, slice(s, 0, end))",
            "    reverse(out)",
            "    return out",
            "}",
            "",
        ],
        "ws_len": [
            "fn __py_ws_len(s: string, i: int, seps: bool) -> int {",
            "    let b = byte_at(s, i)",
            # Python whitespace also includes \x1c-\x1f
            # (file/group/record/unit separators).
            "    if b == 32 || (b >= 9 && b <= 13) || "
            "(seps && b >= 28 && b <= 31) {",
            "        return 1",
            "    }",
            "    if i + 1 < len(s) && b == 194 {",
            "        let b1 = byte_at(s, i + 1)",
            "        if b1 == 133 || b1 == 160 {",
            "            return 2",
            "        }",
            "    }",
            "    if i + 2 < len(s) {",
            "        let b1 = byte_at(s, i + 1)",
            "        let b2 = byte_at(s, i + 2)",
            "        if b == 225 && b1 == 154 && b2 == 128 {",
            "            return 3",
            "        }",
            "        if b == 226 && b1 == 128 && "
            "((b2 >= 128 && b2 <= 138) || b2 == 168 || "
            "b2 == 169 || b2 == 175) {",
            "            return 3",
            "        }",
            "        if b == 226 && b1 == 129 && b2 == 159 {",
            "            return 3",
            "        }",
            "        if b == 227 && b1 == 128 && b2 == 128 {",
            "            return 3",
            "        }",
            "    }",
            "    return 0",
            "}",
            "",
        ],
        "split_ws": [
            "fn __py_split_ws(s: string, maxsplit: int) "
            "-> [string] {",
            "    let mut out = split(\"\", \",\")",
            "    let mut i = 0",
            "    while i < len(s) {",
            "        while i < len(s) && __py_ws_len(s, i, true) > 0 {",
            "            i += __py_ws_len(s, i, true)",
            "        }",
            "        if i >= len(s) {",
            "            break",
            "        }",
            "        if maxsplit >= 0 && len(out) == maxsplit {",
            "            push(out, slice(s, i, len(s)))",
            "            return out",
            "        }",
            "        let start = i",
            "        while i < len(s) && __py_ws_len(s, i, true) == 0 {",
            "            i += __py_char_len(s, i)",
            "        }",
            "        push(out, slice(s, start, i))",
            "    }",
            "    return out",
            "}",
            "",
        ],
        "rsplit_ws": [
            "fn __py_rsplit_ws(s: string, maxsplit: int) "
            "-> [string] {",
            "    let mut starts = []",
            "    let mut ends = []",
            "    let mut i = 0",
            "    while i < len(s) {",
            "        while i < len(s) && __py_ws_len(s, i, true) > 0 {",
            "            i += __py_ws_len(s, i, true)",
            "        }",
            "        if i >= len(s) {",
            "            break",
            "        }",
            "        push(starts, i)",
            "        while i < len(s) && __py_ws_len(s, i, true) == 0 {",
            "            i += __py_char_len(s, i)",
            "        }",
            "        push(ends, i)",
            "    }",
            "    let mut out = split(\"\", \",\")",
            "    let n = len(starts)",
            "    if n == 0 {",
            "        return out",
            "    }",
            "    let mut first = 0",
            "    if maxsplit >= 0 && n > maxsplit + 1 {",
            "        first = n - maxsplit - 1",
            "        push(out, slice(s, starts[0], ends[first]))",
            "        first += 1",
            "    }",
            "    let mut k = first",
            "    while k < n {",
            "        push(out, slice(s, starts[k], ends[k]))",
            "        k += 1",
            "    }",
            "    return out",
            "}",
            "",
        ],
        "strip": [
            "fn __py_strip(s: string, left: bool, right: bool, "
            "seps: bool) -> string {",
            "    let mut start = 0",
            "    if left {",
            "        while start < len(s) && "
            "__py_ws_len(s, start, seps) > 0 {",
            "            start += __py_ws_len(s, start, seps)",
            "        }",
            "    }",
            "    let mut end = len(s)",
            "    if right {",
            "        end = start",
            "        let mut i = start",
            "        while i < len(s) {",
            "            let w = __py_ws_len(s, i, seps)",
            "            if w > 0 {",
            "                i += w",
            "            } else {",
            "                i += __py_char_len(s, i)",
            "                end = i",
            "            }",
            "        }",
            "    }",
            "    return slice(s, start, end)",
            "}",
            "",
        ],
        "strip_chars": [
            "fn __py_strip_chars(s: string, chars: string, "
            "left: bool, right: bool) -> string {",
            "    let mut start = 0",
            "    if left {",
            "        while start < len(s) {",
            "            let n = __py_char_len(s, start)",
            "            if !contains(chars, "
            "slice(s, start, start + n)) {",
            "                break",
            "            }",
            "            start += n",
            "        }",
            "    }",
            "    let mut end = len(s)",
            "    if right {",
            "        end = start",
            "        let mut i = start",
            "        while i < len(s) {",
            "            let n = __py_char_len(s, i)",
            "            i += n",
            "            if !contains(chars, slice(s, i - n, i)) {",
            "                end = i",
            "            }",
            "        }",
            "    }",
            "    return slice(s, start, end)",
            "}",
            "",
        ],
        "str_cmp": [
            "fn __py_str_cmp(a: string, b: string) -> int {",
            "    let mut i = 0",
            "    while i < len(a) && i < len(b) {",
            "        let x = byte_at(a, i)",
            "        let y = byte_at(b, i)",
            "        if x != y {",
            "            return x - y",
            "        }",
            "        i += 1",
            "    }",
            "    return len(a) - len(b)",
            "}",
            "",
        ],
        "min_float": [
            "fn __py_min_float(a: float, b: float) -> float {",
            "    if b < a {",
            "        return b",
            "    }",
            "    return a",
            "}",
            "",
        ],
        "max_float": [
            "fn __py_max_float(a: float, b: float) -> float {",
            "    if b > a {",
            "        return b",
            "    }",
            "    return a",
            "}",
            "",
        ],
        "min_str": [
            "fn __py_min_str(a: string, b: string) -> string {",
            "    if __py_str_cmp(a, b) <= 0 {",
            "        return a",
            "    }",
            "    return b",
            "}",
            "",
        ],
        "max_str": [
            "fn __py_max_str(a: string, b: string) -> string {",
            "    if __py_str_cmp(a, b) >= 0 {",
            "        return a",
            "    }",
            "    return b",
            "}",
            "",
        ],
    }

    HELPERS.update({
        "parse_int": [
            "fn __py_parse_int(s: string) -> int {",
            "    let t = __py_strip(s, true, true, false)",
            "    let mut out = \"\"",
            "    let mut i = 0",
            "    let mut digits = 0",
            "    let mut prev_digit = false",
            "    if i < len(t) && (byte_at(t, i) == 43 || "
            "byte_at(t, i) == 45) {",
            "        out += slice(t, i, i + 1)",
            "        i += 1",
            "    }",
            "    while i < len(t) {",
            "        let b = byte_at(t, i)",
            "        if b >= 48 && b <= 57 {",
            "            out += slice(t, i, i + 1)",
            "            digits += 1",
            "            prev_digit = true",
            "        } else if b == 95 && prev_digit && "
            "i + 1 < len(t) && byte_at(t, i + 1) >= 48 && "
            "byte_at(t, i + 1) <= 57 {",
            "            prev_digit = false",
            "        } else {",
            "            __py_trap(\"invalid literal for int() "
            "(only ASCII digits are converted; Unicode "
            "decimal digits are not supported)\")",
            "        }",
            "        i += 1",
            "    }",
            "    if digits == 0 {",
            "        __py_trap(\"invalid literal for int() "
            "(only ASCII digits are converted; Unicode "
            "decimal digits are not supported)\")",
            "    }",
            "    return parse_int(out)",
            "}",
            "",
        ],
        "parse_int_base": [
            "fn __py_parse_int_base(s: string, base_in: int) "
            "-> int {",
            "    let t = __py_strip(s, true, true, false)",
            "    let mut base = base_in",
            "    if base != 0 && (base < 2 || base > 36) {",
            "        __py_trap(\"int() base must be >= 2 and <= 36\")",
            "    }",
            "    let mut i = 0",
            "    let mut neg = false",
            "    if i < len(t) && (byte_at(t, i) == 43 || "
            "byte_at(t, i) == 45) {",
            "        neg = byte_at(t, i) == 45",
            "        i += 1",
            "    }",
            "    let mut prefix = 0",
            "    if i + 1 < len(t) && byte_at(t, i) == 48 {",
            "        let c = byte_at(t, i + 1)",
            "        if c == 120 || c == 88 {",
            "            prefix = 16",
            "        }",
            "        if c == 111 || c == 79 {",
            "            prefix = 8",
            "        }",
            "        if c == 98 || c == 66 {",
            "            prefix = 2",
            "        }",
            "    }",
            "    if base == 0 {",
            "        if prefix > 0 {",
            "            base = prefix",
            "            i += 2",
            "        } else {",
            "            base = 10",
            "            if i + 1 < len(t) && byte_at(t, i) == 48 "
            "&& byte_at(t, i + 1) != 95 {",
            "                __py_trap(\"invalid literal for int() "
            "(only ASCII digits are converted; Unicode "
            "decimal digits are not supported)\")",
            "            }",
            "        }",
            "    } else if prefix == base {",
            "        i += 2",
            "    }",
            "    let mut acc = 0",
            "    let mut digits = 0",
            "    let mut prev_digit = false",
            "    let mut first = true",
            "    while i < len(t) {",
            "        let b = byte_at(t, i)",
            "        if b == 95 {",
            "            if !prev_digit && !first {",
            "                __py_trap(\"invalid literal for int() "
            "(only ASCII digits are converted; Unicode "
            "decimal digits are not supported)\")",
            "            }",
            "            if i + 1 >= len(t) {",
            "                __py_trap(\"invalid literal for int() "
            "(only ASCII digits are converted; Unicode "
            "decimal digits are not supported)\")",
            "            }",
            "            prev_digit = false",
            "            i += 1",
            "            continue",
            "        }",
            "        let mut d = 0 - 1",
            "        if b >= 48 && b <= 57 {",
            "            d = b - 48",
            "        }",
            "        if b >= 97 && b <= 122 {",
            "            d = b - 87",
            "        }",
            "        if b >= 65 && b <= 90 {",
            "            d = b - 55",
            "        }",
            "        if d < 0 || d >= base {",
            "            __py_trap(\"invalid literal for int() "
            "(only ASCII digits are converted; Unicode "
            "decimal digits are not supported)\")",
            "        }",
            "        if acc < ((0 - 9223372036854775807 - 1) + d) "
            "/ base {",
            "            __py_trap(\"int() literal out of range\")",
            "        }",
            "        acc = acc * base - d",
            "        digits += 1",
            "        prev_digit = true",
            "        first = false",
            "        i += 1",
            "    }",
            "    if digits == 0 || !prev_digit {",
            "        __py_trap(\"invalid literal for int() "
            "(only ASCII digits are converted; Unicode "
            "decimal digits are not supported)\")",
            "    }",
            "    if neg {",
            "        return acc",
            "    }",
            "    if acc == 0 - 9223372036854775807 - 1 {",
            "        __py_trap(\"int() literal out of range\")",
            "    }",
            "    return 0 - acc",
            "}",
            "",
        ],
        "parse_float": [
            "fn __py_parse_float(s: string) -> float {",
            "    let t = __py_strip(s, true, true, false)",
            "    let low = lower(t)",
            "    if low == \"inf\" || low == \"+inf\" || "
            "low == \"infinity\" || low == \"+infinity\" {",
            "        return 1.0 / 0.0",
            "    }",
            "    if low == \"-inf\" || low == \"-infinity\" {",
            "        return (0.0 - 1.0) / 0.0",
            "    }",
            "    if low == \"nan\" || low == \"+nan\" || "
            "low == \"-nan\" {",
            "        return 0.0 / 0.0",
            "    }",
            "    let mut out = \"\"",
            "    let mut i = 0",
            "    let mut digits = 0",
            "    let mut prev_digit = false",
            "    if i < len(t) && (byte_at(t, i) == 43 || "
            "byte_at(t, i) == 45) {",
            "        out += slice(t, i, i + 1)",
            "        i += 1",
            "    }",
            "    let mut seen_dot = false",
            "    while i < len(t) {",
            "        let b = byte_at(t, i)",
            "        if b >= 48 && b <= 57 {",
            "            out += slice(t, i, i + 1)",
            "            digits += 1",
            "            prev_digit = true",
            "            i += 1",
            "        } else if b == 95 && prev_digit && "
            "i + 1 < len(t) && byte_at(t, i + 1) >= 48 && "
            "byte_at(t, i + 1) <= 57 {",
            "            prev_digit = false",
            "            i += 1",
            "        } else if b == 46 && !seen_dot {",
            "            seen_dot = true",
            "            prev_digit = false",
            "            out += \".\"",
            "            i += 1",
            "        } else {",
            "            break",
            "        }",
            "    }",
            "    if digits == 0 {",
            "        __py_trap(\"could not convert string "
            "to float (only ASCII digits are converted; "
            "Unicode decimal digits are not supported)\")",
            "    }",
            "    if i < len(t) && (byte_at(t, i) == 101 || "
            "byte_at(t, i) == 69) {",
            "        out += \"e\"",
            "        i += 1",
            "        if i < len(t) && (byte_at(t, i) == 43 || "
            "byte_at(t, i) == 45) {",
            "            out += slice(t, i, i + 1)",
            "            i += 1",
            "        }",
            "        let mut edigits = 0",
            "        let mut eprev = false",
            "        while i < len(t) {",
            "            let b = byte_at(t, i)",
            "            if b >= 48 && b <= 57 {",
            "                out += slice(t, i, i + 1)",
            "                edigits += 1",
            "                eprev = true",
            "            } else if b == 95 && eprev && "
            "i + 1 < len(t) && byte_at(t, i + 1) >= 48 && "
            "byte_at(t, i + 1) <= 57 {",
            "                eprev = false",
            "            } else {",
            "                __py_trap(\"could not convert string "
            "to float (only ASCII digits are converted; "
            "Unicode decimal digits are not supported)\")",
            "            }",
            "            i += 1",
            "        }",
            "        if edigits == 0 {",
            "            __py_trap(\"could not convert string "
            "to float (only ASCII digits are converted; "
            "Unicode decimal digits are not supported)\")",
            "        }",
            "    }",
            "    if i != len(t) {",
            "        __py_trap(\"could not convert string "
            "to float (only ASCII digits are converted; "
            "Unicode decimal digits are not supported)\")",
            "    }",
            "    return parse_float(out)",
            "}",
            "",
        ],
    })

    # Helper dependencies: emitting a helper pulls in what it calls.
    HELPER_DEPS = {
        "upper": ["trap"],
        "lower": ["trap"],
        "pow_int": ["trap", "mul"],
        "pow_float": ["trap"],
        "add": ["trap"], "sub": ["trap"], "mul": ["trap"],
        "neg": ["trap"], "abs_int": ["trap"],
        "lshift": ["trap"], "rshift": ["trap"], "floordiv": ["trap"],
        "div": ["trap"],
        "ord": ["trap", "char_len"],
        "chr": ["trap"],
        "str_at": ["trap", "cp_len", "cp_to_byte", "char_len"],
        "str_slice": ["cp_len", "slice_bound", "cp_to_byte",
                      "char_len"],
        "find": ["cp_len", "range_norm", "cp_to_byte", "char_len",
                 "cp_prefix"],
        "rfind": ["cp_len", "range_norm", "cp_to_byte", "char_len",
                  "cp_prefix"],
        "index": ["trap", "find"],
        "count": ["cp_len", "range_norm", "cp_to_byte", "char_len"],
        "startswith": ["cp_len", "range_norm", "cp_to_byte",
                       "char_len"],
        "endswith": ["cp_len", "range_norm", "cp_to_byte",
                     "char_len"],
        "split": ["trap"],
        "rsplit": ["trap"],
        "split_ws": ["ws_len", "char_len"],
        "rsplit_ws": ["ws_len", "char_len"],
        "strip": ["ws_len", "char_len"],
        "strip_chars": ["char_len"],
        "min_str": ["str_cmp"],
        "max_str": ["str_cmp"],
        "parse_int": ["trap", "strip"],
        "parse_int_base": ["trap", "strip"],
        "parse_float": ["trap", "strip"],
    }

    def list_helper_lines(self, name):
        """Generated [int]/[string] helpers: list_at_int,
        concat_string, pop_int, ..."""
        for et in ("int", "string"):
            if not name.endswith("_" + et):
                continue
            kind = name[:-(len(et) + 1)]
            ty = "[%s]" % et
            empty = "[]" if et == "int" else 'split("", ",")'
            fn = "__py_" + name
            if kind == "list_at":
                return [
                    "fn %s(xs: %s, i: int) -> %s {" % (fn, ty, et),
                    "    let idx = __py_norm_index(i, len(xs))",
                    "    if idx < 0 || idx >= len(xs) {",
                    "        __py_trap(\"list index out of range\")",
                    "    }",
                    "    return xs[idx]",
                    "}",
                    "",
                ]
            if kind == "list_slice":
                return [
                    "fn %s(xs: %s, lo: int, hi: int, has_hi: bool) "
                    "-> %s {" % (fn, ty, ty),
                    "    let n = len(xs)",
                    "    let a = __py_slice_bound(lo, n)",
                    "    let mut b = n",
                    "    if has_hi {",
                    "        b = __py_slice_bound(hi, n)",
                    "    }",
                    "    if b < a {",
                    "        b = a",
                    "    }",
                    "    let mut out = %s" % empty,
                    "    let mut i = a",
                    "    while i < b {",
                    "        push(out, xs[i])",
                    "        i += 1",
                    "    }",
                    "    return out",
                    "}",
                    "",
                ]
            if kind == "concat":
                return [
                    "fn %s(a: %s, b: %s) -> %s {" % (fn, ty, ty, ty),
                    "    let mut out = copy(a)",
                    "    let mut i = 0",
                    "    while i < len(b) {",
                    "        push(out, b[i])",
                    "        i += 1",
                    "    }",
                    "    return out",
                    "}",
                    "",
                ]
            if kind == "repeat_list":
                return [
                    "fn %s(xs: %s, n: int) -> %s {" % (fn, ty, ty),
                    "    let mut out = %s" % empty,
                    "    let mut k = 0",
                    "    while k < n {",
                    "        let mut i = 0",
                    "        while i < len(xs) {",
                    "            push(out, xs[i])",
                    "            i += 1",
                    "        }",
                    "        k += 1",
                    "    }",
                    "    return out",
                    "}",
                    "",
                ]
            if kind == "contains":
                return [
                    "fn %s(xs: %s, v: %s) -> bool {" % (fn, ty, et),
                    "    let mut i = 0",
                    "    while i < len(xs) {",
                    "        if xs[i] == v {",
                    "            return true",
                    "        }",
                    "        i += 1",
                    "    }",
                    "    return false",
                    "}",
                    "",
                ]
            if kind == "list_eq":
                return [
                    "fn %s(a: %s, b: %s) -> bool {" % (fn, ty, ty),
                    "    if len(a) != len(b) {",
                    "        return false",
                    "    }",
                    "    let mut i = 0",
                    "    while i < len(a) {",
                    "        if a[i] != b[i] {",
                    "            return false",
                    "        }",
                    "        i += 1",
                    "    }",
                    "    return true",
                    "}",
                    "",
                ]
            if kind == "list_index":
                return [
                    "fn %s(xs: %s, v: %s) -> int {" % (fn, ty, et),
                    "    let mut i = 0",
                    "    while i < len(xs) {",
                    "        if xs[i] == v {",
                    "            return i",
                    "        }",
                    "        i += 1",
                    "    }",
                    "    __py_trap(\"value not in list\")",
                    "    return 0 - 1",
                    "}",
                    "",
                ]
            if kind == "list_count":
                return [
                    "fn %s(xs: %s, v: %s) -> int {" % (fn, ty, et),
                    "    let mut n = 0",
                    "    let mut i = 0",
                    "    while i < len(xs) {",
                    "        if xs[i] == v {",
                    "            n += 1",
                    "        }",
                    "        i += 1",
                    "    }",
                    "    return n",
                    "}",
                    "",
                ]
            if kind == "list_remove":
                return [
                    "fn %s(xs: %s, v: %s) {" % (fn, ty, et),
                    "    let mut i = 0",
                    "    while i < len(xs) {",
                    "        if xs[i] == v {",
                    "            remove_at(xs, i)",
                    "            return",
                    "        }",
                    "        i += 1",
                    "    }",
                    "    __py_trap(\"list.remove(x): x not in list\")",
                    "}",
                    "",
                ]
            if kind == "pop":
                return [
                    "fn %s(xs: %s, i: int) -> %s {" % (fn, ty, et),
                    "    let idx = __py_norm_index(i, len(xs))",
                    "    if idx < 0 || idx >= len(xs) {",
                    "        __py_trap(\"pop index out of range\")",
                    "    }",
                    "    let v = xs[idx]",
                    "    remove_at(xs, idx)",
                    "    return v",
                    "}",
                    "",
                ]
            if kind == "insert":
                return [
                    "fn %s(xs: %s, i: int, v: %s) {" % (fn, ty, et),
                    "    let mut idx = i",
                    "    if idx < 0 {",
                    "        idx += len(xs)",
                    "        if idx < 0 {",
                    "            idx = 0",
                    "        }",
                    "    }",
                    "    if idx > len(xs) {",
                    "        idx = len(xs)",
                    "    }",
                    "    insert(xs, idx, v)",
                    "}",
                    "",
                ]
        return None

    def helper_lines(self):
        want = set(self.helpers)
        queue = list(want)
        while queue:
            h = queue.pop()
            for dep in self.HELPER_DEPS.get(h, []):
                if dep not in want:
                    want.add(dep)
                    queue.append(dep)
            if h.startswith(("list_at_", "list_slice_", "pop_",
                             "list_index_", "list_remove_")):
                for dep in ("trap", "norm_index", "slice_bound"):
                    if dep not in want:
                        want.add(dep)
                        queue.append(dep)
        lines = []
        for h in sorted(want):
            if h in self.HELPERS:
                lines += self.HELPERS[h]
            else:
                gen = self.list_helper_lines(h)
                if gen is None:
                    raise AssertionError("unknown helper " + h)
                lines += gen
        return lines

    def preregister(self, tree):
        """Best-effort signatures so a function may call one
        defined later (Python resolves at call time). Only
        annotation/default-provable signatures are registered;
        convert_function overwrites with the exact signature."""
        for node in tree.body:
            if not isinstance(node, ast.FunctionDef):
                continue
            try:
                ptypes = []
                defaults = [None] * (len(node.args.args) -
                                     len(node.args.defaults)) + \
                    list(node.args.defaults)
                for arg, default in zip(node.args.args, defaults):
                    t = self.ann_type(node, arg.annotation, allow_list=True)
                    if t is None and default is not None:
                        t = self.literal_type(default)
                    if t is None:
                        raise Refuse("unprovable")
                    ptypes.append(t)
                ret = self.ann_type(node, node.returns)
            except Refuse:
                self.diags = [d for d in self.diags
                              if d.line != node.lineno]
                continue
            self.functions.setdefault(node.name, (ptypes, ret))

    def prescan_globals(self, tree):
        """Module-level names/types (and dict key-order variables)
        so functions can read globals defined anywhere at module
        level. Emission still happens in source order."""
        for node in tree.body:
            stmts = [node]
            for s in stmts:
                target = None
                value = None
                if isinstance(s, ast.Assign) and \
                        len(s.targets) == 1 and \
                        isinstance(s.targets[0], ast.Name):
                    target, value = s.targets[0].id, s.value
                elif isinstance(s, ast.AnnAssign) and \
                        isinstance(s.target, ast.Name) and \
                        s.value is not None:
                    target, value = s.target.id, s.value
                if target is None or target == "__all__":
                    continue
                t = self.type_hint(value, self.module_env)
                if isinstance(value, ast.Dict):
                    t = "map"
                if t is not None:
                    self.module_env[target] = t
                if t == "map" and target not in self.module_order:
                    if isinstance(value, ast.Name) and \
                            value.id in self.module_order:
                        self.module_order[target] = \
                            self.module_order[value.id]
                    else:
                        self.module_order[target] = self.fresh("keys")
                self.globals.add(target)

    def check_module_order(self, tree):
        """Python executes a module top to bottom: a name binds
        only when its def/class/assignment runs, and the main
        guard runs where it stands. Ache hoists functions and
        initializes globals before main, so converting a use
        that precedes its definition would silently turn a
        Python NameError into a working program. Refuse those;
        deferred function bodies may still forward-reference.

        The call graph covers methods as well as top-level
        functions: an immediately-executed ``c.m()`` runs the
        method body now, so its references (and anything it
        calls, transitively) must already be defined. Receiver
        types are tracked where provable (constructor, annotated
        parameter, alias); an unprovable receiver conservatively
        unions every method of that name, because refusing is
        safe and guessing is not."""
        for sub in ast.walk(tree):
            if isinstance(sub, ast.Name) and \
                    sub.id == "__all__" and \
                    isinstance(sub.ctx, ast.Load):
                self.diag(sub, "unsupported",
                          "reading __all__ is not converted; "
                          "its assignments are dropped")
        top = set()
        top_fns = set()
        class_methods = {}   # class -> {method: [FunctionDef]}
        for node in tree.body:
            if isinstance(node, ast.FunctionDef):
                top.add(node.name)
                top_fns.add(node.name)
            elif isinstance(node, ast.ClassDef):
                top.add(node.name)
                methods = class_methods.setdefault(node.name, {})
                for item in node.body:
                    if isinstance(item, ast.FunctionDef):
                        methods.setdefault(item.name, []).append(item)
            elif isinstance(node, ast.Assign):
                for t in node.targets:
                    if isinstance(t, ast.Name):
                        top.add(t.id)
            elif isinstance(node, ast.AnnAssign) and \
                    isinstance(node.target, ast.Name) and \
                    node.value is not None:
                top.add(node.target.id)

        def ann_type_name(ann):
            """Annotation -> coarse type marker for receiver
            tracking (class name, scalar, or container kind)."""
            if isinstance(ann, ast.Name):
                if ann.id in SCALARS:
                    return SCALARS[ann.id]
                if ann.id in class_methods:
                    return ann.id
                if ann.id in ("list", "tuple", "set", "frozenset"):
                    return "list"
                if ann.id == "dict":
                    return "map"
                return None
            if isinstance(ann, ast.Subscript) and \
                    isinstance(ann.value, ast.Name):
                if ann.value.id in ("list", "tuple", "set",
                                    "frozenset"):
                    return "list"
                if ann.value.id == "dict":
                    return "map"
            return None

        # Return-annotation types, for ``f().m()`` receivers.
        # Conflicting duplicate definitions prove nothing.
        fn_return = {}
        method_return = {}
        for node in tree.body:
            if isinstance(node, ast.FunctionDef):
                t = ann_type_name(node.returns)
                if node.name in fn_return and \
                        fn_return[node.name] != t:
                    fn_return[node.name] = None
                else:
                    fn_return[node.name] = t
            elif isinstance(node, ast.ClassDef):
                for item in node.body:
                    if isinstance(item, ast.FunctionDef):
                        key = (node.name, item.name)
                        t = ann_type_name(item.returns)
                        if key in method_return and \
                                method_return[key] != t:
                            method_return[key] = None
                        else:
                            method_return[key] = t

        global_types = {}    # name -> {type markers assigned}

        def note_type(table, name, t):
            # None marks "assigned something unprovable", which
            # poisons the set so resolution stays conservative.
            table.setdefault(name, set()).add(t)

        def single(types):
            if types and len(types) == 1:
                return next(iter(types))
            return None

        def resolve_type(expr, local_types, bound):
            """Coarse type of an expression, or None if the
            receiver of a method call on it is unprovable."""
            if isinstance(expr, ast.Name):
                if expr.id in local_types:
                    return single(local_types[expr.id])
                if expr.id in bound:
                    return None
                return single(global_types.get(expr.id))
            if isinstance(expr, ast.Constant):
                return self.literal_type(expr)
            if isinstance(expr, (ast.List, ast.Tuple, ast.Set)):
                return "list"
            if isinstance(expr, ast.Dict):
                return "map"
            if isinstance(expr, ast.JoinedStr):
                return "string"
            if isinstance(expr, ast.Call):
                f = expr.func
                if isinstance(f, ast.Name):
                    if f.id not in bound:
                        if f.id in class_methods:
                            return f.id
                        if f.id in top_fns:
                            return fn_return.get(f.id)
                    return {"str": "string", "chr": "string",
                            "int": "int", "len": "int",
                            "ord": "int", "float": "float",
                            "bool": "bool", "list": "list",
                            "tuple": "list", "set": "list",
                            "dict": "map"}.get(f.id)
                if isinstance(f, ast.Attribute):
                    rt = resolve_type(f.value, local_types, bound)
                    if rt in class_methods:
                        return method_return.get((rt, f.attr))
                    if rt == "string" and f.attr in (
                            "upper", "lower", "strip", "lstrip",
                            "rstrip", "join", "replace", "title",
                            "capitalize"):
                        return "string"
                    if rt == "string" and f.attr in (
                            "split", "rsplit"):
                        return "list"
                    if f.attr == "copy" and rt in (
                            "list", "map", "string"):
                        return rt
                    if f.attr == "keys" and rt == "map":
                        return "list"
                return None
            if isinstance(expr, ast.Subscript):
                bt = resolve_type(expr.value, local_types, bound)
                if isinstance(expr.slice, ast.Slice):
                    return bt if bt in ("string", "list") else None
                if bt == "string":
                    return "string"
                if bt == "map":
                    return "int"
                return None
            if isinstance(expr, ast.Compare):
                return "bool"
            if isinstance(expr, ast.UnaryOp):
                if isinstance(expr.op, ast.Not):
                    return "bool"
                return resolve_type(expr.operand, local_types,
                                    bound)
            if isinstance(expr, (ast.BoolOp, ast.IfExp)):
                parts = expr.values if isinstance(
                    expr, ast.BoolOp) else (expr.body, expr.orelse)
                types = {resolve_type(p, local_types, bound)
                         for p in parts}
                return single(types)
            if isinstance(expr, ast.BinOp):
                lt = resolve_type(expr.left, local_types, bound)
                rt = resolve_type(expr.right, local_types, bound)
                if isinstance(expr.op, ast.Div):
                    return "float"
                if lt is not None and lt == rt and lt in (
                        "int", "float", "string", "list"):
                    return lt
                if lt == "string" or rt == "string":
                    return "string"
                return None
            return None

        def method_targets(call, local_types, bound):
            """Callable keys a method call may run. A provable
            receiver narrows to one method; a provably builtin
            receiver runs no user method; anything else unions
            every method with that name."""
            attr = call.func.attr
            recv = call.func.value
            if isinstance(recv, ast.Name) and \
                    recv.id in class_methods and \
                    recv.id not in bound and \
                    attr in class_methods[recv.id]:
                return [("method", recv.id, attr)]
            rt = resolve_type(recv, local_types, bound)
            if rt in class_methods:
                if attr in class_methods[rt]:
                    return [("method", rt, attr)]
                return []
            if rt is not None:
                return []
            return [("method", cls, attr)
                    for cls, methods in class_methods.items()
                    if attr in methods]

        # Module-level object types, in source order, so a
        # top-level ``c = C(1)`` makes ``c.m()`` provable.
        for node in tree.body:
            target = None
            value = None
            ann = None
            if isinstance(node, ast.Assign) and \
                    len(node.targets) == 1 and \
                    isinstance(node.targets[0], ast.Name):
                target, value = node.targets[0].id, node.value
            elif isinstance(node, ast.AnnAssign) and \
                    isinstance(node.target, ast.Name) and \
                    node.value is not None:
                target, value, ann = (node.target.id, node.value,
                                      node.annotation)
            if target is not None:
                # Never narrow a receiver on an annotation:
                # Python does not check it against the value,
                # so c: C = D(1) holds a D.
                t = resolve_type(value, {}, frozenset())
                note_type(global_types, target, t)

        def all_args(fn):
            args = list(fn.args.posonlyargs) + list(fn.args.args)
            args += list(fn.args.kwonlyargs)
            if fn.args.vararg is not None:
                args.append(fn.args.vararg)
            if fn.args.kwarg is not None:
                args.append(fn.args.kwarg)
            return args

        def callable_info(fn, self_class=None):
            """(free top-level names the body loads, callable
            keys the body may call). Signature expressions are
            excluded: decorators/defaults/annotations run at
            definition time, not call time, and are checked as
            immediate expressions there."""
            bound = {a.arg for a in all_args(fn)}
            local_types = {}
            if self_class is not None and fn.args.args:
                note_type(local_types, fn.args.args[0].arg,
                          self_class)
            for a in all_args(fn):
                t = ann_type_name(a.annotation)
                if t is not None:
                    note_type(local_types, a.arg, t)

            def scan(stmts):
                for s in stmts:
                    if isinstance(s, ast.Assign) and \
                            len(s.targets) == 1 and \
                            isinstance(s.targets[0], ast.Name):
                        note_type(
                            local_types, s.targets[0].id,
                            resolve_type(s.value, local_types,
                                         bound))
                    elif isinstance(s, ast.AnnAssign) and \
                            isinstance(s.target, ast.Name):
                        t = resolve_type(s.value, local_types,
                                         bound) \
                            if s.value is not None else None
                        note_type(local_types, s.target.id, t)
                    elif isinstance(s, ast.For) and \
                            isinstance(s.target, ast.Name):
                        t = None
                        if isinstance(s.iter, ast.Call) and \
                                isinstance(s.iter.func, ast.Name) \
                                and s.iter.func.id == "range":
                            t = "int"
                        elif resolve_type(s.iter, local_types,
                                          bound) == "string":
                            t = "string"
                        note_type(local_types, s.target.id, t)
                    for field in ("body", "orelse", "finalbody"):
                        sub = getattr(s, field, None)
                        if isinstance(sub, list):
                            scan([x for x in sub
                                  if isinstance(x, ast.stmt)])
                    for handler in getattr(s, "handlers", []):
                        scan(handler.body)

            scan(fn.body)
            loads = set()
            calls = set()
            for stmt in fn.body:
                for sub in ast.walk(stmt):
                    if isinstance(sub, ast.Name) and \
                            isinstance(sub.ctx, ast.Store):
                        bound.add(sub.id)
                    elif isinstance(sub, ast.Name) and \
                            isinstance(sub.ctx, ast.Load):
                        loads.add(sub.id)
            for stmt in fn.body:
                for sub in ast.walk(stmt):
                    if not isinstance(sub, ast.Call):
                        continue
                    if isinstance(sub.func, ast.Name):
                        if sub.func.id in top_fns and \
                                sub.func.id not in bound:
                            calls.add(("fn", sub.func.id))
                    elif isinstance(sub.func, ast.Attribute):
                        calls.update(method_targets(
                            sub, local_types, bound))
            return (loads - bound) & top, calls

        callable_refs = {}
        callable_calls = {}

        def add_callable(key, fn, self_class=None):
            refs, calls = callable_info(fn, self_class)
            callable_refs.setdefault(key, set()).update(refs)
            callable_calls.setdefault(key, set()).update(calls)

        for node in tree.body:
            if isinstance(node, ast.FunctionDef):
                add_callable(("fn", node.name), node)
            elif isinstance(node, ast.ClassDef):
                for item in node.body:
                    if isinstance(item, ast.FunctionDef):
                        add_callable(("method", node.name,
                                      item.name), item,
                                     self_class=node.name)

        def closure(key, seen=None):
            seen = set() if seen is None else seen
            if key in seen:
                return set()
            seen.add(key)
            refs = set(callable_refs.get(key, ()))
            for callee in callable_calls.get(key, ()):
                refs |= closure(callee, seen)
            return refs

        def immediate_loads(node, bound=frozenset()):
            if isinstance(node, ast.Name) and \
                    isinstance(node.ctx, ast.Load):
                if node.id not in bound:
                    yield node
                return
            if isinstance(node, ast.Lambda):
                for d in node.args.defaults:
                    yield from immediate_loads(d, bound)
                for d in node.args.kw_defaults:
                    if d is not None:
                        yield from immediate_loads(d, bound)
                return
            if isinstance(node, (ast.ListComp, ast.SetComp,
                                 ast.DictComp, ast.GeneratorExp)):
                inner = set(bound)
                for gen in node.generators:
                    yield from immediate_loads(gen.iter, inner)
                    for sub in ast.walk(gen.target):
                        if isinstance(sub, ast.Name):
                            inner.add(sub.id)
                    for cond in gen.ifs:
                        yield from immediate_loads(cond, inner)
                if isinstance(node, ast.DictComp):
                    yield from immediate_loads(node.key, inner)
                    yield from immediate_loads(node.value, inner)
                else:
                    yield from immediate_loads(node.elt, inner)
                return
            for child in ast.iter_child_nodes(node):
                yield from immediate_loads(child, bound)

        def signature_exprs(fn):
            """(expression, is_annotation) pairs Python
            evaluates when the def statement itself runs."""
            exprs = [(d, False) for d in fn.decorator_list]
            exprs += [(d, False) for d in fn.args.defaults]
            exprs += [(d, False) for d in fn.args.kw_defaults
                      if d is not None]
            exprs += [(a.annotation, True) for a in all_args(fn)
                      if a.annotation is not None]
            if fn.returns is not None:
                exprs.append((fn.returns, True))
            return exprs

        def check_guard_annotations(stmts, known, shadowed):
            """Annotated assignments in the main guard are
            module-level in Python, so their annotations are
            evaluated (unlike function-local annotations, which
            are not). Validate each against the names bound at
            that point in the guard."""
            for s in stmts:
                if isinstance(s, ast.AnnAssign):
                    self.check_evaluated_annotation(
                        s, s.annotation, known, shadowed=shadowed)
                    if isinstance(s.target, ast.Name) and \
                            s.value is not None:
                        known.add(s.target.id)
                        shadowed.add(s.target.id)
                elif isinstance(s, ast.Assign):
                    for t in s.targets:
                        if isinstance(t, ast.Name):
                            known.add(t.id)
                            shadowed.add(t.id)
                elif isinstance(s, ast.For):
                    # The body may run zero times, so bindings
                    # made in it (target included) do not leak
                    # past the loop; the else clause runs with
                    # only the pre-loop bindings guaranteed.
                    body_known, body_shadowed = set(known), \
                        set(shadowed)
                    for sub in ast.walk(s.target):
                        if isinstance(sub, ast.Name):
                            body_known.add(sub.id)
                            body_shadowed.add(sub.id)
                    check_guard_annotations(s.body, body_known,
                                            body_shadowed)
                    check_guard_annotations(s.orelse, set(known),
                                            set(shadowed))
                elif isinstance(s, ast.While):
                    check_guard_annotations(s.body, set(known),
                                            set(shadowed))
                    check_guard_annotations(s.orelse, set(known),
                                            set(shadowed))
                elif isinstance(s, ast.If):
                    body_known, body_shadowed = set(known), \
                        set(shadowed)
                    check_guard_annotations(s.body, body_known,
                                            body_shadowed)
                    else_known, else_shadowed = set(known), \
                        set(shadowed)
                    check_guard_annotations(s.orelse, else_known,
                                            else_shadowed)
                    # Only names bound on both paths are bound
                    # afterwards; a conditionally-bound name
                    # must not satisfy a later annotation.
                    joined = body_known & else_known
                    known.clear()
                    known.update(joined)
                    joined = body_shadowed & else_shadowed
                    shadowed.clear()
                    shadowed.update(joined)
                # Nested def/class bodies are refused by the
                # converter, and their local annotations are
                # not evaluated, so they are not scanned here.

        # Generated method functions share the Ache top-level
        # namespace with user names.
        method_fn_names = set()
        for cls, methods in class_methods.items():
            for method in methods:
                if method == "__init__":
                    continue
                generated = "%s_%s" % (cls, method)
                if generated in method_fn_names:
                    self.diag(
                        tree, "unsupported",
                        "methods of two classes generate the "
                        "same Ache function name %r; rename a "
                        "class or method" % generated)
                method_fn_names.add(generated)

        def check_redefinition(node, name, allow_all=False):
            # Python rebinds a top-level name freely, but the
            # converted Ache cannot: a second definition is a
            # duplicate fn/struct/let, and a reassignment is a
            # bare top-level assignment Ache rejects. Refuse
            # instead of emitting code that does not compile.
            # Repeated __all__ assignments are dropped by the
            # converter, so they alone may repeat.
            if allow_all and name == "__all__" and \
                    defined_kinds.get(name) in (None, "var"):
                return
            if name in defined_kinds:
                self.diag(node, "unsupported",
                          "top-level name %r is defined more "
                          "than once; Python rebinds it but Ache "
                          "top level cannot hold a second "
                          "definition or a bare reassignment, so "
                          "rename one of them" % name)
            if name in method_fn_names:
                self.diag(node, "unsupported",
                          "top-level name %r collides with the "
                          "generated function for a method of "
                          "the same name; rename one of them"
                          % name)

        defined = set()
        defined_kinds = {}   # name -> "fn" / "class" / "var"
        guard_seen = False
        for idx, node in enumerate(tree.body):
            if isinstance(node, (ast.FunctionDef, ast.ClassDef)):
                check_redefinition(node, node.name)
            elif isinstance(node, ast.Assign):
                seen_targets = set()
                for t in node.targets:
                    if isinstance(t, ast.Name):
                        if t.id in seen_targets:
                            self.diag(node, "unsupported",
                                      "top-level name %r is "
                                      "defined more than once; "
                                      "Python rebinds it but Ache "
                                      "top level cannot hold a "
                                      "second definition or a bare "
                                      "reassignment, so rename one "
                                      "of them" % t.id)
                        seen_targets.add(t.id)
                        check_redefinition(node, t.id,
                                           allow_all=True)
                        if t.id == "__all__":
                            # Dropped, so the right-hand side
                            # must be a pure list of string
                            # literals: anything else would
                            # drop a call or a NameError.
                            v = node.value
                            if not isinstance(
                                    v, (ast.List, ast.Tuple)) or \
                                    not all(
                                        isinstance(e, ast.Constant)
                                        and isinstance(e.value, str)
                                        for e in v.elts):
                                self.diag(
                                    node, "unsupported",
                                    "__all__ must be a list of "
                                    "string literals to convert")
            elif isinstance(node, ast.AnnAssign) and \
                    isinstance(node.target, ast.Name) and \
                    node.value is not None:
                if node.target.id == "__all__":
                    self.diag(node, "unsupported",
                              "annotated __all__ is not "
                              "converted; use a plain "
                              "__all__ = [...] assignment")
                check_redefinition(node, node.target.id)
            elif isinstance(node, ast.If) and \
                    self._is_main_guard(node):
                if guard_seen:
                    self.diag(node, "unsupported",
                              "more than one main guard; the "
                              "converted program would define "
                              "main twice")
                guard_seen = True
            immediate = []
            if isinstance(node, ast.Assign):
                immediate = [(node.value, False)]
            elif isinstance(node, ast.AnnAssign):
                immediate = [(node.annotation, True)]
                if node.value is not None:
                    immediate.append((node.value, False))
            elif isinstance(node, ast.FunctionDef):
                immediate = signature_exprs(node)
            elif isinstance(node, ast.ClassDef):
                immediate = [(d, False) for d in node.decorator_list]
                immediate += [(b, False) for b in node.bases]
                immediate += [(k.value, False)
                              for k in node.keywords]
                for item in node.body:
                    if isinstance(item, ast.FunctionDef):
                        immediate += signature_exprs(item)
            elif isinstance(node, ast.If) and \
                    self._is_main_guard(node):
                later = [n for n in tree.body[idx + 1:]
                         if isinstance(n, (ast.FunctionDef,
                                           ast.ClassDef,
                                           ast.Assign, ast.AnnAssign))]
                if later:
                    self.diag(node, "unsupported-order",
                              "the main guard runs before the "
                              "definitions below it in Python; "
                              "move it after them")
                check_guard_annotations(
                    node.body, set(defined),
                    set(defined_kinds))
            for expr, is_annotation in immediate:
                for load in immediate_loads(expr):
                    if load.id in top and load.id not in defined \
                            and not (is_annotation and
                                     load.id in PY_BUILTINS):
                        self.diag(load, "unsupported-order",
                                  "name '%s' is used before it is "
                                  "defined at module level; Python "
                                  "raises NameError here" % load.id)
                for sub in ast.walk(expr):
                    if not isinstance(sub, ast.Call):
                        continue
                    targets = []
                    label = None
                    if isinstance(sub.func, ast.Name) and \
                            sub.func.id in defined and \
                            sub.func.id in top_fns:
                        targets = [("fn", sub.func.id)]
                        label = sub.func.id
                    elif isinstance(sub.func, ast.Attribute):
                        # Only a class already defined can have
                        # instances whose method runs here.
                        targets = [
                            k for k in method_targets(
                                sub, {}, frozenset())
                            if k[1] in defined]
                        label = "." + sub.func.attr + "()"
                    if not targets:
                        continue
                    missing = set()
                    for key in targets:
                        missing |= closure(key)
                    # A builtin name the module shadows later
                    # still resolves to the builtin at this
                    # point; the converter either translates
                    # the builtin or refuses the shadowed call.
                    missing -= defined
                    missing -= PY_BUILTINS
                    if missing:
                        self.diag(sub, "unsupported-order",
                                  "calling '%s' here runs before "
                                  "'%s' is defined at module "
                                  "level; Python raises "
                                  "NameError here"
                                  % (label, sorted(missing)[0]))
            if isinstance(node, ast.AnnAssign):
                # Module-level annotations are evaluated, so a
                # dropped one must not hide a NameError or a
                # side effect. Function-local annotations are
                # not evaluated and stay accepted as-is.
                self.check_evaluated_annotation(
                    node, node.annotation, defined,
                    shadowed=set(defined_kinds))
            if isinstance(node, ast.FunctionDef):
                defined.add(node.name)
                defined_kinds[node.name] = "fn"
            elif isinstance(node, ast.ClassDef):
                defined.add(node.name)
                defined_kinds[node.name] = "class"
            elif isinstance(node, ast.Assign):
                for t in node.targets:
                    if isinstance(t, ast.Name):
                        defined.add(t.id)
                        defined_kinds[t.id] = "var"
            elif isinstance(node, ast.AnnAssign) and \
                    isinstance(node.target, ast.Name) and \
                    node.value is not None:
                defined.add(node.target.id)
                defined_kinds[node.target.id] = "var"

    def run(self):
        try:
            tree = ast.parse(self.source)
        except SyntaxError as e:
            return {"ok": False, "ache_code": None,
                    "diagnostics": [{"line": e.lineno or 0,
                                     "code": "syntax",
                                     "message": str(e)}]}
        # Pass 1: register class names so annotations resolve.
        for node in tree.body:
            if isinstance(node, ast.ClassDef):
                self.classes.setdefault(node.name, [])
        self.order_declared = set()
        self.in_stmt_call = False
        self.scope_declared = set()
        self.module_declared = set()
        self.prescan_globals(tree)
        self.preregister(tree)
        self.dict_order = self.module_order
        self.scope_declared = self.module_declared
        lines = []
        try:
            self.check_module_order(tree)
            for idx, node in enumerate(tree.body):
                self.top_idx = idx
                if isinstance(node, (ast.FunctionDef,
                                     ast.ClassDef)):
                    self.top_order.setdefault(node.name, idx)
                elif isinstance(node, ast.Assign):
                    for t in node.targets:
                        if isinstance(t, ast.Name):
                            self.top_order.setdefault(t.id, idx)
                elif isinstance(node, ast.AnnAssign) and \
                        isinstance(node.target, ast.Name):
                    self.top_order.setdefault(node.target.id, idx)
                if isinstance(node, ast.FunctionDef):
                    lines += self.convert_function(node)
                elif isinstance(node, ast.ClassDef):
                    lines += self.convert_class(node)
                elif isinstance(node, ast.Assign):
                    if len(node.targets) == 1 and isinstance(
                            node.targets[0], ast.Name):
                        name = node.targets[0].id
                        if name == "__all__":
                            continue
                        self.dict_order = self.module_order
                        lines += self.declare(
                            name, node.value, self.module_env, "")
                    else:
                        self.diag(node, "unsupported",
                                  "module-level assignment target")
                elif isinstance(node, ast.AnnAssign):
                    self.dict_order = self.module_order
                    lines += self.s_AnnAssign(
                        node, self.module_env, 0, "")
                elif isinstance(node, ast.Expr) and isinstance(
                        node.value, ast.Constant):
                    continue
                elif isinstance(node, ast.If) and \
                        self._is_main_guard(node):
                    self.dict_order = self.module_order
                    self.param_structs = set()
                    self.param_lists = set()
                    self.scope_declared = set(self.module_declared)
                    lines.append("fn main() {")
                    lines += self.block(node.body, self.module_env, 1)
                    lines += ["}", ""]
                elif isinstance(node, (ast.Import, ast.ImportFrom)):
                    self.diag(node, "unsupported-import",
                              "imports are not converted; inline the "
                              "dependency or convert it as its own "
                              "library first")
                else:
                    self.diag(node, "unsupported",
                              "module-level %s" % type(node).__name__)
        except Refuse:
            return {"ok": False, "ache_code": None,
                    "diagnostics": [d.as_dict() for d in self.diags]}
        code = "\n".join(self.helper_lines() + lines).rstrip() + "\n"
        return {"ok": True, "ache_code": code, "diagnostics": []}

    def _is_main_guard(self, node):
        t = node.test
        return isinstance(t, ast.Compare) and \
            isinstance(t.left, ast.Name) and t.left.id == "__name__" and \
            len(t.comparators) == 1 and \
            isinstance(t.comparators[0], ast.Constant) and \
            t.comparators[0].value == "__main__"


def convert_python(source, name="library"):
    return Converter(source, name).run()
