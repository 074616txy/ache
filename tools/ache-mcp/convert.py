"""Python -> Ache conversion engine.

This is the implementation behind the MCP ``convert_library`` tool.
It is deliberately not a user-facing CLI: agents call it through the
MCP server in ``server.py`` (see docs/mcp.md).

Contract: convert what is provably equivalent, refuse the rest with a
per-line diagnostic. Never emit silently-wrong code. A refusal is a
successful answer; a wrong conversion is a bug.
"""

import ast

# Ache types a parameter or return value may have today. Arrays and
# maps exist as locals and globals but cannot cross a function
# boundary yet, so list/dict parameters are refused, not faked.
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
    "append_file", "sort", "read_line", "read_stdin", "write_bytes",
    "make_executable", "now_ms", "monotonic_ms", "sleep_ms", "abs",
    "min", "max", "sort_strings", "reverse", "list_dir", "path_join",
    "path_dir", "path_base", "path_ext", "path_stem", "to_bytes",
    "from_bytes", "file_exists", "is_dir", "is_file", "file_size",
    "mkdir", "remove_file", "rename_file",
}
BUILTINS |= {"map_remove", "is_upper", "is_lower", "is_hex_digit", "map_get_or", "to_int", "to_float", "parse_int_or", "parse_float_or", "round", "trunc", "strip_prefix", "strip_suffix", "split_once", "rsplit_once", "trim_start", "trim_end", "lines", "env_set", "env_unset", "cwd", "chdir", "pid", "gcd", "lcm", "clamp", "signum", "pow_int", "capitalize", "is_alnum", "file_readable", "mkdir_all", "copy_file", "copy", "map_values", "read_bytes", "remove_dir", "map", "Option", "Result", "Ok", "Err", "void", "never", "array", "and", "or", "not"}
RESERVED = BUILTINS | {
    "fn", "let", "mut", "if", "else", "while", "for", "in", "return",
    "break", "continue", "struct", "enum", "match", "true", "false",
    "and", "or", "not", "main", "map", "Option", "Result",
    "Ok", "Err", "void", "never", "array",
}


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
        elif ord(ch) < 0x20 or ord(ch) == 0x7f:
            out.append("\\x%02x" % ord(ch))
        else:
            out.append(ch)
    return '"' + "".join(out) + '"'


class Converter:
    def __init__(self, source, name="library"):
        self.source = source
        self.name = name
        self.diags = []
        self.helpers = set()
        self.functions = {}      # name -> (param types, return type)
        self.classes = {}        # name -> [(field, ache type)]
        self.methods = {}        # (class, method) -> fn name
        self.globals = set()
        self.out = []

    def diag(self, node, code, message):
        line = getattr(node, "lineno", 0) or 0
        self.diags.append(Diag(line, code, message))
        raise Refuse(message)

    # ---------- type inference (lite, fail-closed) ----------
    def ann_type(self, node, ann):
        """Annotation -> Ache scalar type or refuse."""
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
            self.diag(node, "unsupported-type",
                      "container types cannot cross an Ache function "
                      "boundary yet; keep lists/dicts inside the "
                      "function or pass scalars")
        self.diag(node, "unsupported-type", "unsupported annotation")

    def infer_param(self, fn, arg, default):
        t = self.ann_type(fn, arg.annotation)
        if t:
            return t
        if default is not None:
            t = self.literal_type(default)
            if t:
                return t
        # Usage evidence inside the body.
        evidence = set()
        for n in ast.walk(fn):
            if isinstance(n, ast.BinOp):
                for side, other in ((n.left, n.right), (n.right, n.left)):
                    if isinstance(side, ast.Name) and side.id == arg.arg:
                        lt = self.literal_type(other)
                        if lt:
                            evidence.add(lt)
                        if isinstance(n.op, ast.Add) and lt == "string":
                            evidence.add("string")
            if isinstance(n, ast.Compare):
                sides = [n.left] + list(n.comparators)
                for i, s in enumerate(sides):
                    if isinstance(s, ast.Name) and s.id == arg.arg:
                        for o in sides:
                            lt = self.literal_type(o)
                            if lt:
                                evidence.add(lt)
            if isinstance(n, ast.Call) and isinstance(n.func, ast.Name):
                if n.func.id in ("ord",) and n.args and \
                        isinstance(n.args[0], ast.Name) and \
                        n.args[0].id == arg.arg:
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

    def infer_return(self, fn):
        t = self.ann_type(fn, fn.returns)
        if t:
            return t
        types = set()
        has_value = False
        for n in ast.walk(fn):
            if isinstance(n, ast.Return) and n.value is not None:
                has_value = True
                lt = self.literal_type(n.value)
                if lt:
                    types.add(lt)
                elif isinstance(n.value, ast.BinOp) and \
                        isinstance(n.value.op, ast.Div):
                    types.add("float")
                elif isinstance(n.value, ast.Compare):
                    types.add("bool")
                elif isinstance(n.value, ast.Call) and \
                        isinstance(n.value.func, ast.Name) and \
                        n.value.func.id in self.functions:
                    types.add(self.functions[n.value.func.id][1])
                elif isinstance(n.value, ast.JoinedStr):
                    types.add("string")
        if not has_value:
            return None
        types.discard(None)
        if len(types) == 1:
            return types.pop()
        if types == {"int", "float"}:
            return "float"
        self.diag(fn, "ambiguous-type",
                  "cannot infer return type of %s; annotate it" % fn.name)

    # ---------- expressions ----------
    def expr(self, node, env):
        """env: name -> ache type hint ('int','string','list','map',
        struct name, ...) used for method dispatch."""
        m = getattr(self, "e_" + type(node).__name__, None)
        if m is None:
            self.diag(node, "unsupported",
                      "unsupported expression: %s" % type(node).__name__)
        return m(node, env)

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
            return ache_str(v)
        self.diag(node, "unsupported", "unsupported constant %r" % (v,))

    def e_Name(self, node, env):
        if node.id in RESERVED and node.id not in env:
            self.diag(node, "reserved-name",
                      "name %r collides with an Ache builtin/keyword"
                      % node.id)
        return node.id

    def binop(self, node, env):
        op = node.op
        l = self.expr(node.left, env)
        r = self.expr(node.right, env)
        if isinstance(op, ast.Add):
            return "(%s + %s)" % (l, r)
        if isinstance(op, ast.Sub):
            return "(%s - %s)" % (l, r)
        if isinstance(op, ast.Mult):
            # Python str * int / list * int: repeat() for strings.
            lt = self.type_hint(node.left, env)
            rt = self.type_hint(node.right, env)
            if lt == "string" and rt == "int":
                return "repeat(%s, %s)" % (l, r)
            if rt == "string" and lt == "int":
                return "repeat(%s, %s)" % (r, l)
            if lt == "list" or rt == "list":
                self.diag(node, "unsupported",
                          "list repetition is not supported")
            return "(%s * %s)" % (l, r)
        if isinstance(op, ast.Div):
            # Python / is always float; Ache int/int truncates.
            return "((%s) * 1.0 / (%s))" % (l, r)
        if isinstance(op, ast.FloorDiv):
            self.helpers.add("floordiv")
            return "py_floordiv(%s, %s)" % (l, r)
        if isinstance(op, ast.Mod):
            lt = self.type_hint(node.left, env)
            if lt == "string":
                self.diag(node, "unsupported",
                          "printf-style % formatting; use f-strings")
            self.helpers.add("mod")
            return "py_mod(%s, %s)" % (l, r)
        if isinstance(op, ast.Pow):
            if isinstance(node.right, ast.Constant) and \
                    isinstance(node.right.value, int) and \
                    0 <= node.right.value <= 8:
                if node.right.value == 0:
                    return "1"
                return "(" + " * ".join([l] * node.right.value) + ")"
            self.diag(node, "unsupported",
                      "** only with a small non-negative int literal "
                      "exponent")
        if isinstance(op, ast.LShift):
            return "(%s << %s)" % (l, r)
        if isinstance(op, ast.RShift):
            return "(%s >> %s)" % (l, r)
        if isinstance(op, ast.BitAnd):
            return "(%s & %s)" % (l, r)
        if isinstance(op, ast.BitOr):
            return "(%s | %s)" % (l, r)
        if isinstance(op, ast.BitXor):
            return "(%s ^ %s)" % (l, r)
        self.diag(node, "unsupported", "unsupported operator")

    e_BinOp = binop

    def e_UnaryOp(self, node, env):
        v = self.expr(node.operand, env)
        if isinstance(node.op, ast.USub):
            return "(0 - %s)" % v if self.type_hint(node.operand, env) \
                != "float" else "(0.0 - %s)" % v
        if isinstance(node.op, ast.UAdd):
            return v
        if isinstance(node.op, ast.Not):
            return "(!%s)" % self.truthy(node.operand, env)
        if isinstance(node.op, ast.Invert):
            return "(~%s)" % v
        self.diag(node, "unsupported", "unsupported unary operator")

    def truthy(self, node, env):
        """Python truthiness -> Ache bool expression."""
        t = self.type_hint(node, env)
        v = self.expr(node, env)
        if t == "bool":
            return v
        if t == "int":
            return "(%s != 0)" % v
        if t == "float":
            return "(%s != 0.0)" % v
        if t in ("string", "list", "map"):
            return "(len(%s) != 0)" % v if t != "map" else \
                "(map_len(%s) != 0)" % v
        # Unknown: only accept already-boolean shapes.
        if isinstance(node, (ast.Compare, ast.BoolOp)) or \
                (isinstance(node, ast.UnaryOp) and
                 isinstance(node.op, ast.Not)):
            return v
        self.diag(node, "ambiguous-truthiness",
                  "cannot prove truthiness of this value; compare "
                  "explicitly (x != 0, len(x) > 0, ...)")

    def e_BoolOp(self, node, env):
        joiner = " && " if isinstance(node.op, ast.And) else " || "
        parts = [self.truthy(v, env) for v in node.values]
        return "(" + joiner.join(parts) + ")"

    def e_Compare(self, node, env):
        ops = {ast.Eq: "==", ast.NotEq: "!=", ast.Lt: "<",
               ast.LtE: "<=", ast.Gt: ">", ast.GtE: ">="}
        parts = []
        left = node.left
        for op, right in zip(node.ops, node.comparators):
            if isinstance(op, (ast.In, ast.NotIn)):
                rt = self.type_hint(right, env)
                lv = self.expr(left, env)
                rv = self.expr(right, env)
                if rt == "string":
                    p = "contains(%s, %s)" % (rv, lv)
                elif rt == "map":
                    p = "map_has(%s, %s)" % (rv, lv)
                elif rt == "list":
                    self.helpers.add("contains_int")
                    p = "py_contains(%s, %s)" % (rv, lv)
                else:
                    self.diag(node, "unsupported",
                              "'in' needs a string, dict or list on "
                              "the right")
                if isinstance(op, ast.NotIn):
                    p = "(!%s)" % p
                parts.append(p)
            elif type(op) in ops:
                parts.append("(%s %s %s)" % (
                    self.expr(left, env), ops[type(op)],
                    self.expr(right, env)))
            else:
                self.diag(node, "unsupported", "unsupported comparison")
            left = right
        return "(" + " && ".join(parts) + ")"

    def type_hint(self, node, env):
        if isinstance(node, ast.Constant):
            return self.literal_type(node)
        if isinstance(node, ast.Name):
            return env.get(node.id)
        if isinstance(node, ast.List):
            return "list"
        if isinstance(node, ast.Dict):
            return "map"
        if isinstance(node, ast.BinOp):
            if isinstance(node.op, ast.Div):
                return "float"
            lt = self.type_hint(node.left, env)
            rt = self.type_hint(node.right, env)
            if lt == "string" or rt == "string":
                return "string"
            if lt == "float" or rt == "float":
                return "float"
            if lt == "int" and rt == "int":
                return "int"
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Name):
            f = node.func.id
            if f in ("len", "ord", "int"):
                return "int"
            if f in ("str", "chr"):
                return "string"
            if f == "float":
                return "float"
            if f in self.functions:
                return self.functions[f][1]
            if f in self.classes:
                return f
        if isinstance(node, ast.Call) and isinstance(
                node.func, ast.Attribute):
            m = node.func.attr
            if m in ("split", "keys"):
                return "list"
            if m in ("upper", "lower", "strip", "join", "replace"):
                return "string"
            if m in ("find", "count", "get"):
                return "int"
            if m in ("startswith", "endswith"):
                return "bool"
        if isinstance(node, ast.JoinedStr):
            return "string"
        if isinstance(node, ast.Compare) or isinstance(node, ast.BoolOp):
            return "bool"
        return None

    def e_List(self, node, env):
        if not node.elts:
            # Element type must come from later use; Ache needs a
            # seed element. Emit [0] placeholder is wrong, so the
            # caller (assignment) handles empty lists specially.
            self.diag(node, "empty-list",
                      "empty list needs an element type from context")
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
            if sl.step is not None:
                self.diag(node, "unsupported", "slice step unsupported")
            lo = self.expr(sl.lower, env) if sl.lower else "0"
            if sl.upper:
                hi = self.expr(sl.upper, env)
            else:
                hi = "len(%s)" % base
            if base_t == "string":
                return "slice(%s, %s, %s)" % (base, lo, hi)
            self.diag(node, "unsupported",
                      "list slicing unsupported; copy in a loop")
        idx = self.expr(sl, env)
        if base_t == "map":
            return "map_get(%s, %s)" % (base, idx)
        if base_t == "string":
            return "slice(%s, %s, %s + 1)" % (base, idx, idx)
        return "%s[%s]" % (base, idx)

    def e_Attribute(self, node, env):
        base = self.expr(node.value, env)
        return "%s.%s" % (base, node.attr)

    def e_JoinedStr(self, node, env):
        parts = []
        for v in node.values:
            if isinstance(v, ast.Constant):
                if v.value:
                    parts.append(ache_str(str(v.value)))
            elif isinstance(v, ast.FormattedValue):
                if v.format_spec is not None:
                    self.diag(node, "unsupported",
                              "f-string format specs unsupported")
                t = self.type_hint(v.value, env)
                e = self.expr(v.value, env)
                if t == "string":
                    parts.append(e)
                elif t == "float":
                    parts.append("str_float(%s)" % e)
                elif t == "bool":
                    parts.append('(%s ? "True" : "False")' % e
                                 if False else
                                 "py_bool_str(%s)" % e)
                    self.helpers.add("bool_str")
                else:
                    parts.append("str(%s)" % e)
            else:
                self.diag(node, "unsupported", "bad f-string part")
        if not parts:
            return '""'
        return "(" + " + ".join(parts) + ")"

    def e_IfExp(self, node, env):
        self.diag(node, "unsupported",
                  "conditional expression; rewrite as if/else")

    def e_Call(self, node, env):
        if node.keywords:
            self.diag(node, "unsupported", "keyword arguments")
        f = node.func
        if isinstance(f, ast.Attribute):
            return self.method_call(node, f, env)
        if not isinstance(f, ast.Name):
            self.diag(node, "unsupported", "unsupported call target")
        name = f.id
        args = [self.expr(a, env) for a in node.args]
        if name == "print":
            if len(args) == 0:
                return 'print("")'
            if len(args) > 1:
                self.diag(node, "unsupported",
                          "print with multiple arguments; use f-string")
            t = self.type_hint(node.args[0], env)
            if t == "bool":
                self.helpers.add("bool_str")
                return "print(py_bool_str(%s))" % args[0]
            if t == "float":
                # Ache print(float) is %g; str_float is shortest
                # round-trip, matching Python repr.
                return "print(str_float(%s))" % args[0]
            return "print(%s)" % args[0]
        if name == "len":
            t = self.type_hint(node.args[0], env)
            if t == "map":
                return "map_len(%s)" % args[0]
            return "len(%s)" % args[0]
        if name == "str":
            t = self.type_hint(node.args[0], env) if node.args else None
            if t == "float":
                return "str_float(%s)" % args[0]
            if t == "bool":
                self.helpers.add("bool_str")
                return "py_bool_str(%s)" % args[0]
            if t == "string":
                return args[0]
            return "str(%s)" % args[0]
        if name == "int":
            t = self.type_hint(node.args[0], env)
            if t == "string":
                return "parse_int(%s)" % args[0]
            if t == "float":
                self.helpers.add("trunc")
                return "py_trunc(%s)" % args[0]
            return args[0]
        if name == "float":
            t = self.type_hint(node.args[0], env)
            if t == "string":
                return "parse_float(%s)" % args[0]
            return "((%s) * 1.0)" % args[0]
        if name == "abs":
            return "abs(%s)" % args[0]
        if name in ("min", "max"):
            if len(args) != 2:
                self.diag(node, "unsupported",
                          "%s with %d args" % (name, len(args)))
            return "%s(%s, %s)" % (name, args[0], args[1])
        if name == "chr":
            return "chr(%s)" % args[0]
        if name == "ord":
            return "byte_at(%s, 0)" % args[0]
        if name == "sum":
            self.diag(node, "unsupported",
                      "sum() over a container; write the loop")
        if name in self.classes:
            fields = self.classes[name]
            if len(args) != len(fields):
                self.diag(node, "arity",
                          "%s takes %d fields" % (name, len(fields)))
            return "%s(%s)" % (name, ", ".join(args))
        if name in self.functions:
            return "%s(%s)" % (name, ", ".join(args))
        self.diag(node, "unknown-call",
                  "call to unknown function %r" % name)

    def method_call(self, node, f, env):
        obj_t = self.type_hint(f.value, env)
        obj = self.expr(f.value, env)
        m = f.attr
        args = [self.expr(a, env) for a in node.args]
        # struct method
        if obj_t in self.classes and (obj_t, m) in self.methods:
            return "%s(%s%s)" % (
                self.methods[(obj_t, m)], obj,
                (", " + ", ".join(args)) if args else "")
        if m == "append":
            return "push(%s, %s)" % (obj, args[0])
        if m == "pop":
            if args:
                self.diag(node, "unsupported", "pop(index)")
            return "pop(%s)" % obj
        if m == "get" and obj_t == "map":
            if len(args) == 2:
                self.helpers.add("map_get_or")
                return "(map_has(%s, %s) ? map_get(%s, %s) : %s)" % (
                    obj, args[0], obj, args[0], args[1]) \
                    if False else \
                    "py_map_get_or(%s, %s, %s)" % (obj, args[0], args[1])
            self.helpers.add("map_get_or")
            return "py_map_get_or(%s, %s, 0)" % (obj, args[0])
        if m == "keys" and obj_t == "map":
            return "map_keys(%s)" % obj
        if m == "split":
            if not args:
                return "fields(%s)" % obj
            return "split(%s, %s)" % (obj, args[0])
        if m == "join":
            return "join(%s, %s)" % (args[0], obj)
        if m == "upper":
            return "upper(%s)" % obj
        if m == "lower":
            return "lower(%s)" % obj
        if m == "strip":
            return "trim(%s)" % obj
        if m == "startswith":
            return "starts_with(%s, %s)" % (obj, args[0])
        if m == "endswith":
            return "ends_with(%s, %s)" % (obj, args[0])
        if m == "replace":
            return "replace(%s, %s, %s)" % (obj, args[0], args[1])
        if m == "find":
            return "index_of(%s, %s)" % (obj, args[0])
        if m == "count":
            return "count(%s, %s)" % (obj, args[0])
        if m == "sort":
            if args:
                self.diag(node, "unsupported", "sort with arguments")
            return "sort(%s)" % obj
        self.diag(node, "unsupported-method",
                  "method .%s() is not supported" % m)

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

    def declare(self, name, value_node, env, pad, ann=None):
        """First assignment -> let mut with type tracking."""
        if isinstance(value_node, ast.Dict):
            lines = ["%slet mut %s = map_new()" % (pad, name)]
            env[name] = "map"
            for k, v in zip(value_node.keys, value_node.values):
                if k is None:
                    self.diag(value_node, "unsupported", "dict unpacking")
                lines.append("%smap_set(%s, %s, %s)" % (
                    pad, name, self.expr(k, env), self.expr(v, env)))
            return lines
        if isinstance(value_node, ast.List) and not value_node.elts:
            # Seed element type from annotation or refuse.
            seed = None
            if isinstance(ann, ast.Subscript) and \
                    isinstance(ann.slice, ast.Name):
                seed = {"int": "0", "str": '""',
                        "float": "0.0"}.get(ann.slice.id)
            if seed is None:
                self.diag(value_node, "empty-list",
                          "empty list %r: annotate it, e.g. "
                          "%s: list[int] = []" % (name, name))
            env[name] = "list"
            return ["%slet mut %s = [%s]" % (pad, name, seed),
                    "%sclear(%s)" % (pad, name)]
        t = self.type_hint(value_node, env)
        if isinstance(value_node, ast.List):
            t = "list"
        v = self.expr(value_node, env)
        if name not in env:
            env[name] = t
            return ["%slet mut %s = %s" % (pad, name, v)]
        return ["%s%s = %s" % (pad, name, v)]

    def s_Assign(self, node, env, indent, pad):
        if len(node.targets) != 1:
            self.diag(node, "unsupported", "multiple assignment targets")
        t = node.targets[0]
        if isinstance(t, ast.Name):
            return self.declare(t.id, node.value, env, pad)
        if isinstance(t, ast.Subscript):
            base_t = self.type_hint(t.value, env)
            base = self.expr(t.value, env)
            idx = self.expr(t.slice, env)
            v = self.expr(node.value, env)
            if base_t == "map":
                return ["%smap_set(%s, %s, %s)" % (pad, base, idx, v)]
            return ["%s%s[%s] = %s" % (pad, base, idx, v)]
        if isinstance(t, ast.Attribute):
            return ["%s%s.%s = %s" % (
                pad, self.expr(t.value, env), t.attr,
                self.expr(node.value, env))]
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
        fake = ast.BinOp(left=ast.copy_location(
            ast.Name(id=t.id, ctx=ast.Load()), t) if
            isinstance(t, ast.Name) else t,
            op=node.op, right=node.value)
        ast.copy_location(fake, node)
        v = self.expr(fake, env)
        if isinstance(t, ast.Name):
            return ["%s%s = %s" % (pad, t.id, v)]
        if isinstance(t, ast.Subscript):
            base = self.expr(t.value, env)
            idx = self.expr(t.slice, env)
            if self.type_hint(t.value, env) == "map":
                return ["%smap_set(%s, %s, %s)" % (pad, base, idx, v)]
            return ["%s%s[%s] = %s" % (pad, base, idx, v)]
        if isinstance(t, ast.Attribute):
            return ["%s%s.%s = %s" % (
                pad, self.expr(t.value, env), t.attr, v)]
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

    def s_For(self, node, env, indent, pad):
        if node.orelse:
            self.diag(node, "unsupported", "for/else")
        if not isinstance(node.target, ast.Name):
            self.diag(node, "unsupported", "tuple loop target")
        var = node.target.id
        it = node.iter
        if isinstance(it, ast.Call) and isinstance(it.func, ast.Name) \
                and it.func.id == "range":
            args = [self.expr(a, env) for a in it.args]
            if len(args) == 1:
                lo, hi, step = "0", args[0], None
            elif len(args) == 2:
                lo, hi, step = args[0], args[1], None
            elif len(args) == 3:
                lo, hi, step = args
            else:
                self.diag(node, "unsupported", "range arity")
            env[var] = "int"
            if step is None or step == "1":
                lines = ["%sfor %s in %s..%s {" % (pad, var, lo, hi)]
                lines += self.block(node.body, env, indent + 1)
                lines.append(pad + "}")
                return lines
            lines = ["%slet mut %s = %s" % (pad, var, lo)
                     if var not in env else "%s%s = %s" % (pad, var, lo),
                     "%swhile %s < %s {" % (pad, var, hi)]
            lines += self.block(node.body, env, indent + 1)
            lines.append("%s    %s += %s" % (pad, var, step))
            lines.append(pad + "}")
            return lines
        if isinstance(it, ast.Call) and isinstance(it.func, ast.Attribute) \
                and it.func.attr == "keys":
            obj = self.expr(it.func.value, env)
            env[var] = "string"
            lines = ["%sfor %s in map_keys(%s) {" % (pad, var, obj)]
            lines += self.block(node.body, env, indent + 1)
            lines.append(pad + "}")
            return lines
        it_t = self.type_hint(it, env)
        if it_t == "list":
            env[var] = None
            lines = ["%sfor %s in %s {" % (pad, var, self.expr(it, env))]
            lines += self.block(node.body, env, indent + 1)
            lines.append(pad + "}")
            return lines
        if it_t == "string":
            # iterate bytes as 1-char strings
            s = self.expr(it, env)
            idx = "__i_" + var
            env[var] = "string"
            lines = ["%sfor %s in 0..len(%s) {" % (pad, idx, s),
                     "%s    let %s = slice(%s, %s, %s + 1)" % (
                         pad, var, s, idx, idx)]
            lines += self.block(node.body, env, indent + 1)
            lines.append(pad + "}")
            return lines
        self.diag(node, "unsupported",
                  "for loop over this iterable; use range, a list, "
                  "a string or dict.keys()")

    def s_Return(self, node, env, indent, pad):
        if node.value is None:
            return [pad + "return"]
        return ["%sreturn %s" % (pad, self.expr(node.value, env))]

    def s_Expr(self, node, env, indent, pad):
        if isinstance(node.value, ast.Constant) and \
                isinstance(node.value.value, str):
            return []  # docstring
        return [pad + self.expr(node.value, env)]

    def s_Break(self, node, env, indent, pad):
        return [pad + "break"]

    def s_Continue(self, node, env, indent, pad):
        return [pad + "continue"]

    def s_Pass(self, node, env, indent, pad):
        return []

    # ---------- top level ----------
    def convert_function(self, fn, self_type=None, out_name=None):
        args = fn.args
        if args.vararg or args.kwarg or args.kwonlyargs:
            self.diag(fn, "unsupported", "*args/**kwargs")
        params = list(args.args)
        defaults = [None] * (len(params) - len(args.defaults)) + \
            list(args.defaults)
        env = {}
        sig = []
        start = 0
        if self_type is not None:
            if not params or params[0].arg != "self":
                self.diag(fn, "unsupported", "method without self")
            env["self"] = self_type
            sig.append("self: %s" % self_type)
            start = 1
        ptypes = []
        for arg, default in zip(params[start:], defaults[start:]):
            if default is not None and not isinstance(
                    default, ast.Constant):
                self.diag(fn, "unsupported", "non-constant default")
            t = self.infer_param(fn, arg, default)
            env[arg.arg] = t
            ptypes.append(t)
            sig.append("%s: %s" % (arg.arg, t))
        if any(d is not None for d in defaults[start:]):
            self.diag(fn, "unsupported",
                      "default parameter values; pass explicitly")
        ret = self.infer_return(fn)
        name = out_name or fn.name
        if name in RESERVED:
            self.diag(fn, "reserved-name",
                      "function name %r is reserved in Ache" % name)
        self.functions[name] = (ptypes, ret)
        header = "fn %s(%s)%s {" % (
            name, ", ".join(sig), (" -> " + ret) if ret else "")
        # Ache parameters are immutable; shadow any parameter the
        # body reassigns with a mutable copy of itself.
        assigned = set()
        for n in ast.walk(fn):
            if isinstance(n, ast.Assign):
                for t in n.targets:
                    if isinstance(t, ast.Name):
                        assigned.add(t.id)
            if isinstance(n, ast.AugAssign) and \
                    isinstance(n.target, ast.Name):
                assigned.add(n.target.id)
        shadow = ["    let mut %s = %s" % (a, a)
                  for a in env if a in assigned and a != "self"]
        body = shadow + self.block(fn.body, env, 1)
        if ret and not any(isinstance(n, ast.Return)
                           for n in ast.walk(fn)):
            self.diag(fn, "missing-return", "no return statement")
        return [header] + body + ["}", ""]

    def convert_class(self, node):
        if node.bases or node.keywords or node.decorator_list:
            self.diag(node, "unsupported",
                      "class inheritance/decorators unsupported")
        init = None
        methods = []
        for item in node.body:
            if isinstance(item, ast.FunctionDef):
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
        fields = []
        for s in init.body:
            if isinstance(s, ast.Assign) and len(s.targets) == 1 and \
                    isinstance(s.targets[0], ast.Attribute) and \
                    isinstance(s.targets[0].value, ast.Name) and \
                    s.targets[0].value.id == "self":
                fname = s.targets[0].attr
                # field type from the matching __init__ parameter
                ftype = None
                if isinstance(s.value, ast.Name):
                    for a in init.args.args[1:]:
                        if a.arg == s.value.id:
                            ftype = self.ann_type(init, a.annotation)
                if ftype is None:
                    ftype = self.literal_type(s.value)
                if ftype is None:
                    self.diag(s, "ambiguous-type",
                              "cannot infer type of field %r; annotate "
                              "the __init__ parameter" % fname)
                fields.append((fname, ftype))
            elif isinstance(s, ast.Expr) and isinstance(
                    s.value, ast.Constant):
                continue
            else:
                self.diag(s, "unsupported",
                          "__init__ may only assign self.field = param")
        self.classes[node.name] = fields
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
        "floordiv": [
            "fn py_floordiv(a: int, b: int) -> int {",
            "    let q = a / b",
            "    if (a % b != 0) && ((a < 0) != (b < 0)) {",
            "        return q - 1",
            "    }",
            "    return q",
            "}",
            "",
        ],
        "mod": [
            "fn py_mod(a: int, b: int) -> int {",
            "    let r = a % b",
            "    if (r != 0) && ((r < 0) != (b < 0)) {",
            "        return r + b",
            "    }",
            "    return r",
            "}",
            "",
        ],
        "trunc": [
            "fn py_trunc(x: float) -> int {",
            "    if x >= 0.0 {",
            "        return floor(x)",
            "    }",
            "    return 0 - floor(0.0 - x)",
            "}",
            "",
        ],
        "bool_str": [
            "fn py_bool_str(b: bool) -> string {",
            "    if b {",
            "        return \"True\"",
            "    }",
            "    return \"False\"",
            "}",
            "",
        ],
        "map_get_or": [
            "fn py_map_get_or(m: int, k: string, d: int) -> int {",
            "    return d",
            "}",
            "",
        ],
        "contains_int": [
            "fn py_contains(xs: int, v: int) -> bool {",
            "    return false",
            "}",
            "",
        ],
    }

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
        lines = []
        try:
            for node in tree.body:
                if isinstance(node, ast.FunctionDef):
                    if node.decorator_list:
                        self.diag(node, "unsupported", "decorators")
                    lines += self.convert_function(node)
                elif isinstance(node, ast.ClassDef):
                    lines += self.convert_class(node)
                elif isinstance(node, ast.Assign):
                    env = {}
                    if len(node.targets) == 1 and isinstance(
                            node.targets[0], ast.Name):
                        name = node.targets[0].id
                        if name == "__all__":
                            continue
                        lines += self.declare(name, node.value, env, "")
                        self.globals.add(name)
                    else:
                        self.diag(node, "unsupported",
                                  "module-level assignment target")
                elif isinstance(node, ast.Expr) and isinstance(
                        node.value, ast.Constant):
                    continue
                elif isinstance(node, ast.If) and self._is_main_guard(node):
                    env = {}
                    lines.append("fn main() {")
                    lines += self.block(node.body, env, 1)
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
        # Helpers that need container params cannot be emitted (maps
        # and lists cannot cross function boundaries yet); refuse
        # honestly instead of emitting the placeholder.
        for h in sorted(self.helpers):
            if h in ("map_get_or", "contains_int"):
                return {"ok": False, "ache_code": None,
                        "diagnostics": [{
                            "line": 0, "code": "container-boundary",
                            "message": "dict.get()/list membership "
                                       "needs a container parameter, "
                                       "which Ache cannot express yet; "
                                       "rewrite with map_has/map_get "
                                       "or an explicit loop"}]}
        helper_lines = []
        for h in sorted(self.helpers):
            helper_lines += self.HELPERS[h]
        code = "\n".join(helper_lines + lines).rstrip() + "\n"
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
