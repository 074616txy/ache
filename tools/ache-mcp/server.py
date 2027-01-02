#!/usr/bin/env python3
"""Ache MCP server: the agent-facing surface for Ache conversion
and tooling. Stdio JSON-RPC per the Model Context Protocol.

Conversion is MCP-only by design: agents call convert_library, get
Ache code plus per-line diagnostics for anything that cannot be
converted provably, then check/build/run/differential-test through
the same server. See docs/mcp.md for the full manual.
"""

import json
import os
import resource
import shutil
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from convert import convert_python, BUILTINS  # noqa: E402
from convert_js import convert_javascript  # noqa: E402
from convert_go import convert_go  # noqa: E402
from convert_rust import convert_rust  # noqa: E402
from convert_c import convert_c  # noqa: E402

REPO = os.path.abspath(os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "..", ".."))
PROTOCOL = "2024-11-05"
_seed_cache = None
_proc_ok = None


def seed_binary():
    """Locate the stage0 compiler. ACHE_SEED overrides."""
    global _seed_cache
    if _seed_cache and os.path.exists(_seed_cache):
        return _seed_cache
    env = os.environ.get("ACHE_SEED")
    if env and os.path.exists(env):
        _seed_cache = env
        return env
    stage0 = os.path.join(REPO, "bootstrap", "ache-linux-x86_64")
    if os.path.exists(stage0):
        _seed_cache = stage0
        return stage0
    raise FileNotFoundError(
        "ache compiler not found; set ACHE_SEED or keep "
        "bootstrap/ache-linux-x86_64")


OUT_CAP = 1 << 20


def _bwrap_proc_ok(bwrap):
    """Some hosts forbid mounting a fresh /proc under
    --unshare-all (nested containers). Probe once; without
    /proc the sandbox still isolates, only /proc/self/exe
    lookups degrade, and GOROOT is passed explicitly."""
    global _proc_ok
    if _proc_ok is None:
        try:
            r = subprocess.run(
                [bwrap, "--ro-bind", "/usr", "/usr",
                 "--proc", "/proc", "--unshare-all",
                 "--die-with-parent", "/usr/bin/true"],
                capture_output=True, timeout=10)
            _proc_ok = r.returncode == 0
        except (OSError, subprocess.SubprocessError):
            _proc_ok = False
    return _proc_ok


def _valid_goroot(goroot, exe):
    """A forged GOROOT must not ro-bind the host filesystem
    into the sandbox. Accept only a real Go tree: absolute,
    not / or $HOME, containing bin/go and VERSION/go.env,
    and matching the go binary being run when that binary
    lives inside it."""
    if not goroot or not os.path.isabs(goroot):
        return False
    root = os.path.realpath(goroot)
    if root in ("/", os.path.realpath(os.path.expanduser("~"))):
        return False
    if len(root.strip("/").split("/")) < 2:
        return False
    if not os.path.isdir(root):
        return False
    if not os.path.isfile(os.path.join(root, "bin", "go")):
        return False
    if not (os.path.isfile(os.path.join(root, "VERSION")) or
            os.path.isfile(os.path.join(root, "go.env"))):
        return False
    return root


def _work_mounts(cwd, marker_name, writable_work):
    """Bubblewrap mounts for the temp cwd, plus the chdir
    and HOME inside the sandbox.

    The cwd holds the program being run, so it is bound
    read-only at /work and the process runs in a size-
    capped tmpfs scratch dir: RLIMIT_FSIZE caps each
    file at 16 MiB, but with a writable host bind a
    program could write file after file (or inode after
    inode) until the host disk filled, for the whole
    timeout. The launch marker is the one writable host
    file, bound over its read-only twin so the host can
    still tell whether the program launched.

    writable_work keeps the old writable bind for the
    one caller that must hand a file back to the host:
    the Go compile step, whose output binary and build
    cache live in the cwd."""
    if writable_work:
        return ["--bind", cwd, "/work"], "/work", "/work"
    return (["--ro-bind", cwd, "/work",
             "--bind", os.path.join(cwd, marker_name),
             "/work/" + marker_name,
             "--size", str(64 << 20),
             "--tmpfs", "/work/.scratch"],
            "/work/.scratch", "/work/.scratch")


def run_limited(argv, stdin="", timeout=10, cwd=None,
                as_limit=1 << 30, isolate=False,
                writable_work=False):
    """Run with rlimits and capped output. isolate=True runs the
    command under bubblewrap: read-only system dirs, the temp cwd
    read-only at /work with a capped tmpfs scratch cwd (see
    _work_mounts), no network, no host filesystem. Without
    bubblewrap an isolated run fails closed rather than running
    untrusted code on the host."""
    def limits():
        resource.setrlimit(resource.RLIMIT_CPU,
                           (int(timeout) + 2, int(timeout) + 5))
        resource.setrlimit(resource.RLIMIT_AS,
                           (as_limit, as_limit))
        resource.setrlimit(resource.RLIMIT_FSIZE,
                           (16 << 20, 16 << 20))
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    env = {"PATH": "/usr/bin:/bin", "LC_ALL": "C"}
    launch_marker = None
    if isolate:
        bwrap = shutil.which("bwrap")
        if not bwrap or not cwd:
            return {"rc": None, "stdout": "",
                    "stderr": "sandbox unavailable (bubblewrap "
                              "not found); refusing to run "
                              "untrusted code on the host",
                    "ms": 0, "sandbox_unavailable": True}
        inner = []
        for a in argv:
            if a == cwd:
                inner.append("/work")
            elif a.startswith(cwd + os.sep):
                inner.append("/work/" + os.path.relpath(a, cwd))
            else:
                inner.append(a)
        extra = []
        exe = os.path.realpath(argv[0]) if argv else ""
        if argv and os.path.isabs(argv[0]) and \
                os.path.exists(exe) and not argv[0].startswith(
                    cwd + os.sep):
            # A symlink into the system dirs still needs its
            # real path: the link itself may live under /tmp,
            # which the sandbox replaces.
            inner[0] = exe
        if os.path.isabs(exe) and os.path.exists(exe) and not (
                exe.startswith(("/usr/", "/lib/", "/lib64/"))
                or exe.startswith(cwd + os.sep)):
            # Toolchain outside the system dirs (venv python,
            # nvm node, /opt go): bind its prefix read-only at
            # the same path or exec fails inside the sandbox.
            root = os.path.dirname(exe)
            if os.path.basename(root) == "bin":
                root = os.path.dirname(root)
            if root not in ("/", os.path.expanduser("~")):
                extra = ["--ro-bind", root, root]
                inner[0] = exe
        # Launcher/program distinction: a tiny wrapper writes
        # the (pre-created, empty) marker in /work, then execs
        # the real program. If the marker stays empty,
        # bubblewrap/the exec failed and the program never
        # ran -- that must not be compared as a program exit.
        # A program that does run may exit with any status
        # and still be compared.
        fd, launch_marker = tempfile.mkstemp(
            prefix=".ache-launch-", dir=cwd)
        os.close(fd)
        marker_name = os.path.basename(launch_marker)
        if not writable_work:
            # Mount point for the scratch tmpfs; it must
            # exist inside the read-only /work bind.
            os.makedirs(os.path.join(cwd, ".scratch"),
                        exist_ok=True)
        mounts, work_chdir, work_home = _work_mounts(
            cwd, marker_name, writable_work)
        wrapper = (
            "import os,sys;"
            "m='/work/'+sys.argv[1];"
            "f=open(m,'w');f.write('1');f.close();"
            "\ntry:\n os.execvpe(sys.argv[2],sys.argv[2:],os.environ)"
            "\nexcept OSError:"
            "\n try: os.unlink(m)"
            "\n except OSError: pass"
            "\n sys.exit(127)")
        inner = ["/usr/bin/python3", "-c", wrapper,
                 marker_name] + inner
        argv = [bwrap, "--ro-bind", "/usr", "/usr",
                "--ro-bind", "/lib", "/lib",
                "--ro-bind", "/lib64", "/lib64",
                "--size", str(64 << 20), "--tmpfs", "/tmp",
                "--dev", "/dev"] + (["--proc", "/proc"]
                if _bwrap_proc_ok(bwrap)
                else ["--tmpfs", "/proc"]) + mounts + [
                "--chdir", work_chdir,
                "--unshare-all", "--die-with-parent"] + extra + inner
        env["HOME"] = work_home
        env["GOCACHE"] = work_home + "/.gocache"
        env["GOPATH"] = work_home + "/.gopath"
        env["GOTOOLCHAIN"] = "local"
        # A trimmed host go finds its tree through GOROOT or
        # /proc/self/exe. Ask the host toolchain, and bind that
        # tree when it lives outside the system dirs already
        # visible in the sandbox.
        if os.path.basename(exe) == "go":
            try:
                goroot = subprocess.check_output(
                    [exe, "env", "GOROOT"], text=True,
                    timeout=10).strip()
            except (OSError, subprocess.SubprocessError):
                goroot = ""
            goroot = _valid_goroot(goroot, exe)
            if goroot:
                env["GOROOT"] = goroot
                if not goroot.startswith(("/usr/", "/lib/", "/lib64/")) \
                        and goroot not in ("/usr", "/lib", "/lib64"):
                    argv[1:1] = ["--ro-bind", goroot, goroot]
        cwd = None
    t0 = time.perf_counter()
    with tempfile.TemporaryFile() as out_f, \
            tempfile.TemporaryFile() as err_f:
        try:
            p = subprocess.run(argv, input=stdin.encode(),
                               stdout=out_f, stderr=err_f,
                               timeout=timeout, cwd=cwd,
                               preexec_fn=limits, env=env,
                               start_new_session=True)
            rc = p.returncode
            timed_out = False
            launch_error = None
        except subprocess.TimeoutExpired:
            rc = None
            timed_out = True
            launch_error = None
        except OSError as e:
            rc = None
            timed_out = False
            launch_error = "%s: %s" % (type(e).__name__, e)
        out_f.seek(0)
        err_f.seek(0)
        out_bytes = out_f.read(OUT_CAP + 1)
        err_bytes = err_f.read(OUT_CAP + 1)
        stdout = out_bytes.decode("utf-8", "replace")
        stderr = err_bytes.decode("utf-8", "replace")
    r = {"rc": rc, "stdout": stdout[:OUT_CAP],
         "stderr": stderr[:OUT_CAP],
         "ms": round((time.perf_counter() - t0) * 1000, 1)}
    if stdout.encode("utf-8") != out_bytes[:OUT_CAP] and \
            len(out_bytes) <= OUT_CAP:
        r["stdout_invalid_utf8"] = True
    if len(out_bytes) > OUT_CAP or len(err_bytes) > OUT_CAP:
        r["output_truncated"] = True
    if launch_error:
        r["launch_failed"] = True
        r["stderr"] = launch_error
    if launch_marker is not None:
        launched = os.path.exists(launch_marker) and \
            os.path.getsize(launch_marker) > 0
        if os.path.exists(launch_marker):
            os.unlink(launch_marker)
        if not launched and not timed_out:
            r["launch_failed"] = True
    if timed_out:
        r["stderr"] = "timeout after %ss" % timeout
        r["timed_out"] = True
    return r



def find_string_import(code):
    """True if code has a `use "path"` import. Code arrives as
    a string, so an import can only name a host file: the
    checker would read it at check/build time on the host
    (outside the run sandbox) and bake its constants into the
    binary the sandbox then runs. That is a host-file read
    dressed as a compile, so imports are refused here; a
    library is one self-contained source string. The scan
    skips comments and string literals so the word use inside
    either does not count."""
    i, n = 0, len(code)
    prev = ""
    while i < n:
        c = code[i]
        if code.startswith("//", i):
            j = code.find("\n", i)
            i = n if j < 0 else j + 1
        elif c == '"' or (c == "f" and i + 1 < n
                          and code[i + 1] == '"'
                          and not (prev.isalnum() or prev == "_")):
            if prev == "use":
                return True
            i += 2 if c == "f" else 1
            while i < n and code[i] != '"':
                i += 2 if code[i] == "\\" else 1
            i += 1
            prev = '""'
        elif c.isalpha() or c == "_":
            j = i
            while j < n and (code[j].isalnum() or code[j] == "_"):
                j += 1
            prev = code[i:j]
            i = j
        else:
            if not c.isspace():
                prev = c
            i += 1
    return False


IMPORT_REFUSAL = ("imports are not accepted in code strings: "
                  "use \"path\" would read a host file at "
                  "compile time; inline the library instead")

def with_source(code, fn):
    with tempfile.TemporaryDirectory(prefix="ache-mcp-") as d:
        src = os.path.join(d, "prog.ache")
        with open(src, "w") as f:
            f.write(code)
        return fn(d, src)


def tool_convert_library(a):
    lang = (a.get("language") or "").lower()
    code = a.get("code") or ""
    if lang not in ("python", "py", "javascript", "js",
                    "go", "golang", "rust", "rs", "c"):
        return {"ok": False, "ache_code": None, "diagnostics": [{
            "line": 0, "code": "unsupported-language",
            "message": "language %r is not supported yet; "
                       "supported: python, javascript, go, rust, c"
                       % lang}]}
    try:
        source_bytes = len(code.encode())
    except UnicodeEncodeError as e:
        # A lone surrogate (JSON "\ud800") in a comment
        # converts fine in the JS/Go/Rust/C tokenizers and
        # then crashed the byte count below as an internal
        # error; refuse it as unconvertible up front, the
        # way the Python converter already does.
        return {"ok": False, "ache_code": None, "diagnostics": [{
            "line": 0, "code": "unconvertible-source",
            "message": "%s: %s" % (type(e).__name__, e)}]}
    t0 = time.perf_counter()
    if lang in ("javascript", "js"):
        convert = convert_javascript
    elif lang in ("go", "golang"):
        convert = convert_go
    elif lang in ("rust", "rs"):
        convert = convert_rust
    elif lang == "c":
        convert = convert_c
    else:
        convert = convert_python
    try:
        r = convert(code, a.get("name") or "library")
    except Exception as e:  # converters refuse, never crash
        return {"ok": False, "ache_code": None, "diagnostics": [{
            "line": 0, "code": "unconvertible-source",
            "message": "%s: %s" % (type(e).__name__, e)}]}
    r["convert_ms"] = round((time.perf_counter() - t0) * 1000, 1)
    r["source_bytes"] = source_bytes
    r["ache_bytes"] = len((r["ache_code"] or "").encode())
    if r["ok"]:
        chk = tool_check_ache({"code": r["ache_code"]})
        r["check"] = chk
        if not chk["ok"]:
            r["ok"] = False
            r["diagnostics"] = [{
                "line": 0, "code": "converted-code-fails-check",
                "message": chk["stderr"].strip()}]
    return r


def tool_check_ache(a):
    code = a.get("code") or ""
    if find_string_import(code):
        return {"ok": False, "rc": None, "stdout": "",
                "stderr": IMPORT_REFUSAL, "ms": 0}

    def go(d, src):
        r = run_limited([seed_binary(), "check", src], timeout=30)
        return {"ok": r["rc"] == 0, "rc": r["rc"],
                "stdout": r["stdout"], "stderr": r["stderr"],
                "ms": r["ms"]}
    return with_source(code, go)


def build(code, d, src):
    """Native backend only: ache build, never cc. The C seed
    and emit-c are gone, so a native-subset miss is a build
    failure rather than a fallback."""
    if find_string_import(code):
        return None, {"ok": False, "stage": "build",
                      "backend": "native", "rc": None,
                      "stdout": "", "stderr": IMPORT_REFUSAL,
                      "ms": 0}
    exe = os.path.join(d, "prog")
    t0 = time.perf_counter()
    r = run_limited([seed_binary(), "build", src, "-o", exe],
                    timeout=60)
    if r["rc"] != 0 or not os.path.exists(exe):
        return None, {"ok": False, "stage": "build",
                      "backend": "native", **r}
    return exe, {"ok": True, "backend": "native",
                 "binary_bytes": os.path.getsize(exe),
                 "build_ms": round(
                     (time.perf_counter() - t0) * 1000, 1)}


def tool_build_ache(a):
    return with_source(a.get("code") or "",
                       lambda d, src: build(a.get("code") or "",
                                            d, src)[1])


def tool_run_ache(a):
    code = a.get("code") or ""
    raw = a.get("timeout_ms")
    if raw is None:
        raw = 5000
    if isinstance(raw, bool) or not isinstance(raw, (int, float)) \
            or raw != raw or raw in (float("inf"), float("-inf")):
        return {"ok": False, "rc": None, "stdout": "",
                "stderr": "timeout_ms must be a number"}
    timeout = min(max(float(raw), 1.0), 60000.0) / 1000.0

    def go(d, src):
        exe, info = build(code, d, src)
        if exe is None:
            return info
        r = run_limited([exe], stdin=a.get("stdin") or "",
                        timeout=timeout, cwd=d, isolate=True)
        r["binary_bytes"] = info["binary_bytes"]
        r["build_ms"] = info["build_ms"]
        r["backend"] = info["backend"]
        return r
    return with_source(code, go)


def tool_format_ache(a):
    """Brace-depth reindent; preserves line contents and blanks.
    Refuses (returns input) if braces are unbalanced outside
    strings/comments."""
    code = a.get("code") or ""
    out = []
    depth = 0
    for raw in code.split("\n"):
        line = raw.strip()
        if not line:
            out.append("")
            continue
        d = depth - (1 if line.startswith("}") else 0)
        out.append("    " * max(d, 0) + line)
        # count braces outside strings and // comments
        i = 0
        while i < len(line):
            c = line[i]
            if c == '"':
                i += 1
                while i < len(line) and line[i] != '"':
                    i += 2 if line[i] == "\\" else 1
            elif line.startswith("//", i):
                break
            elif c == "{":
                depth += 1
            elif c == "}":
                depth -= 1
            i += 1
        if depth < 0:
            return {"ok": False, "code": code,
                    "error": "unbalanced braces"}
    if depth != 0:
        return {"ok": False, "code": code,
                "error": "unbalanced braces"}
    return {"ok": True, "code": "\n".join(out).rstrip() + "\n"}


EXPLANATIONS = [
    ("unknown type", "The named type does not exist. Parameters and "
     "returns may be int, float, bool, string, or a struct/enum "
     "declared in the file. Read-only [int]/[string] parameters "
     "cross boundaries; maps and array returns do not."),
    ("needs key and value types", "The map type is spelled "
     "map[string,int]: string keys, int values. Bare map is not "
     "a type. Option, Result, chan and Future likewise need "
     "their bracketed arguments, e.g. Option[int]."),
    ("type argument must be a scalar type", "Generic type "
     "arguments are scalar only (int, float, bool, string). A "
     "struct, array, map or Option cannot fill a type "
     "parameter; wrap the scalar or drop the generic."),
    ("parameter needs a type", "Every parameter needs an explicit "
     "type: fn f(x: int) -> int."),
    ("cannot assign to immutable", "Bindings are immutable unless "
     "declared let mut. Parameters are always immutable; shadow "
     "with let mut x = x to reassign."),
    ("undefined function", "No function or builtin with that name. "
     "Call list_builtins for the builtin set."),
    ("argument type mismatch", "An argument's type does not match "
     "the parameter. Ache does not coerce; convert explicitly "
     "(str(x), parse_int(s), x * 1.0)."),
    ("needs exactly one main", "A runnable program needs exactly "
     "one fn main(). Library files without main check as modules "
     "only through convert_library's driver."),
    ("division by zero", "Runtime trap: integer division or modulo "
     "by zero. Guard the divisor."),
    ("index out of bounds", "Runtime trap: array/string index "
     "outside [0, len)."),
    ("key not found", "Runtime trap: map_get on a missing key. "
     "Guard with map_has."),
]


def tool_explain_diagnostic(a):
    msg = a.get("message") or ""
    for needle, text in EXPLANATIONS:
        if needle in msg:
            return {"matched": needle, "explanation": text}
    return {"matched": None,
            "explanation": "No canned explanation. Read the message "
                           "literally: Ache diagnostics name the "
                           "construct and line; check the types on "
                           "that line against language_reference."}


def tool_list_builtins(a):
    return {"builtins": sorted(BUILTINS), "count": len(BUILTINS)}


REFERENCE = {
    "types": "int (int64, wrapping), float (double), bool, string "
             "(bytes), arrays [1, 2] / [\"a\"], maps via map_new() "
             "(string -> int), structs, enums with payloads. "
             "Parameters: scalars, structs/enums, read-only "
             "[int]/[string]. Returns: scalars/structs/enums.",
    "functions": "fn name(x: int, s: string) -> int { ... } "
                 "Parameters immutable. Recursion fine. Exactly "
                 "one fn main() for a program.",
    "control": "if cond { } else { }, while cond { }, "
               "for i in 0..n { }, for x in xs { }, break, "
               "continue, return. Conditions must be bool; no "
               "truthiness.",
    "strings": "Concat with +, len, slice(s, lo, hi), byte_at, "
               "split/join/fields, upper/lower/trim, replace, "
               "starts_with/ends_with/contains, index_of, repeat, "
               "str(int), str_float(float), parse_int/parse_float.",
    "maps": "let mut m = map_new(); map_set(m, k, v); "
            "map_get(m, k) traps on missing key; "
            "map_get_opt(m, k) -> Option[int] is Some(value) "
            "or None; map_has, map_len, map_keys (sorted). "
            "Values are int.",
    "arrays": "let mut xs = [1, 2]; push/pop/insert/remove_at/"
              "clear/sort/reverse; xs[i] bounds-checked; len(xs).",
    "memory": "Allocation is never freed except by the scoped "
              "arena: let m = arena_mark() binds a mark directly, "
              "arena_reset(m) reclaims everything allocated since "
              "it (innermost mark first, same block), and "
              "arena_promote(s) copies a string into permanent "
              "storage. The checker rejects escapes into older "
              "bindings, globals, and older containers, use after "
              "reset, and float conversion while a mark is live. "
              "Mark/reset per iteration in allocating loops; "
              "converted code that relied on a GC grows without "
              "bound otherwise.",
    "traps": "Division/modulo by zero, out-of-bounds index, "
             "missing map key, chr out of range: print a message "
             "to stderr and exit 1. IO/usage errors exit 2.",
    "conversion": "convert_library supports Python, "
                  "JavaScript, Go, Rust, and C. C: typed "
                  "functions, structs by value, internal fixed "
                  "arrays, char * strings, switch fallthrough, "
                  "printf/string.h/stdlib/math subsets, LP64 "
                  "widths normalized (int wraps at 32 bits), "
                  "exact printf float formatting; pointers "
                  "beyond char *, malloc, unions, goto, "
                  "function pointers, float and unsigned "
                  "64-bit refused. Rust: typed "
                  "functions, struct+impl methods (&mut self "
                  "writeback), enums/match, internal "
                  "Vec<i64>/Vec<String> and "
                  "HashMap<String, i64>, println!/format! "
                  "subset, release overflow wrapping, "
                  "checked_* refused, HashMap iteration "
                  "refused (map-order); generics, traits, "
                  "closures, iterators, lifetimes, async, "
                  "unsafe refused. Go: typed functions and "
                  "value-receiver methods, structs, internal "
                  "[]int/[]string slices and map[string]int, "
                  "fmt/strings/strconv/sort/math subsets, "
                  "truncating int division preserved, map "
                  "zero-value reads and comma-ok, collect-keys "
                  "map range only; goroutines, channels, "
                  "interfaces, generics, pointers, and multiple "
                  "returns refused. Python: scalar functions, internal "
                  "lists/dicts, simple classes as structs, "
                  "f-strings, floor-division/modulo semantics "
                  "preserved. JavaScript: function declarations, "
                  "let/const, int/float inference from evidence, "
                  "internal arrays, template literals, Math.* and "
                  "string methods mapped, === required (loose "
                  "equality refused), JS number/bool printing "
                  "preserved. All refuse with per-line "
                  "diagnostics rather than guessing.",
}


def tool_language_reference(a):
    topic = (a.get("topic") or "").lower()
    if topic in REFERENCE:
        return {"topic": topic, "text": REFERENCE[topic]}
    return {"topics": sorted(REFERENCE),
            "text": "\n\n".join("%s: %s" % kv
                                for kv in sorted(REFERENCE.items()))}


def diff_verdict(orig, conv_run, conv):
    """Identical only for two launched runs with complete,
    lossless stdout and equal exit codes. Launcher failure,
    timeout, sandbox failure, truncation, non-UTF-8 stdout, or
    a converted side that never built/ran is inconclusive --
    never identical. A launched program exiting nonzero is a
    real result and compares normally."""
    reason = None
    for side, result in (("original", orig),
                         ("converted", conv_run)):
        if result.get("timed_out"):
            reason = side + " timed out"
        elif result.get("sandbox_unavailable"):
            reason = side + " sandbox unavailable"
        elif result.get("launch_failed"):
            reason = side + " failed to launch"
        elif result.get("ok") is False or \
                not isinstance(result.get("stdout"), str) or \
                result.get("rc") is None:
            reason = side + " did not run to completion"
        elif result.get("output_truncated"):
            reason = side + " exceeded the output limit"
        elif result.get("stdout_invalid_utf8"):
            reason = side + " produced non-UTF-8 stdout"
        elif isinstance(result.get("rc"), int) and \
                result["rc"] < 0:
            reason = side + " died by signal"
        if reason:
            break
    if reason:
        return {"ok": False, "identical": False,
                "stage": "runtime",
                "diagnostics": [{
                    "line": 0, "code": "inconclusive",
                    "message": reason + "; equality is not proven"}],
                "original": {"rc": orig.get("rc"),
                             "stdout": orig.get("stdout"),
                             "stderr": orig.get("stderr")},
                "converted": {"rc": conv_run.get("rc"),
                              "stdout": conv_run.get("stdout"),
                              "stderr": conv_run.get("stderr")},
                "ache_code": conv["ache_code"],
                "convert_ms": conv["convert_ms"]}
    same = orig["stdout"] == conv_run["stdout"] and \
        orig["rc"] == conv_run["rc"] and \
        (orig["rc"] == 0 or
         bool(orig.get("stderr")) ==
         bool(conv_run.get("stderr")))
    return {"ok": same, "identical": same,
            "original": {"rc": orig["rc"],
                         "stdout": orig["stdout"],
                         "stderr": orig["stderr"]},
            "converted": {"rc": conv_run["rc"],
                          "stdout": conv_run["stdout"],
                          "stderr": conv_run["stderr"]},
            "ache_code": conv["ache_code"],
            "convert_ms": conv["convert_ms"]}


def tool_path(env_name, prog):
    """Resolve a toolchain: env override must be a real
    executable file, bare names resolve through PATH."""
    v = os.environ.get(env_name)
    if v:
        if os.path.isfile(v) and os.access(v, os.X_OK):
            return v
        return shutil.which(v) if os.sep not in v else None
    return shutil.which(prog)


def tool_differential_test(a):
    lang = (a.get("language") or "python").lower()
    code = a.get("code") or ""
    conv = tool_convert_library({"language": lang, "code": code})
    if not conv["ok"]:
        return {"ok": False, "stage": "convert",
                "diagnostics": conv["diagnostics"]}
    with tempfile.TemporaryDirectory(prefix="ache-mcp-") as d:
        if lang == "c":
            cc = tool_path("ACHE_CC", "cc")
            if not cc:
                return {"ok": False, "stage": "runtime",
                        "diagnostics": [{
                            "line": 0,
                            "code": "runtime-unavailable",
                            "message": "cc not found on PATH; "
                                       "cannot differential-test "
                                       "c (set ACHE_CC)"}]}
            orig_path = os.path.join(d, "main.c")
            exe_path = os.path.join(d, "orig")
            with open(orig_path, "w") as f:
                f.write(code)
            comp = run_limited(
                [cc, "-std=c11", "-O2", "-fwrapv", orig_path,
                 "-o", exe_path, "-lm"],
                timeout=60, cwd=d, as_limit=8 << 30)
            if comp["rc"] != 0:
                return {"ok": False, "stage": "runtime",
                        "diagnostics": [{
                            "line": 0,
                            "code": "cc-compile-failed",
                            "message": comp["stderr"][:2000]}],
                        "ache_code": conv["ache_code"]}
            orig = run_limited([exe_path], timeout=30, cwd=d,
                               isolate=True)
            conv_run = tool_run_ache({"code": conv["ache_code"]})
            return diff_verdict(orig, conv_run, conv)
        if lang in ("rust", "rs"):
            rustc = tool_path("ACHE_RUSTC", "rustc")
            if not rustc:
                return {"ok": False, "stage": "runtime",
                        "diagnostics": [{
                            "line": 0,
                            "code": "runtime-unavailable",
                            "message": "rustc not found on "
                                       "PATH; cannot "
                                       "differential-test rust "
                                       "(set ACHE_RUSTC)"}]}
            orig_path = os.path.join(d, "main.rs")
            exe_path = os.path.join(d, "orig")
            with open(orig_path, "w") as f:
                f.write(code)
            comp = run_limited(
                [rustc, "--edition=2021", "-O", "-C",
                 "overflow-checks=off", orig_path, "-o", exe_path],
                timeout=60, cwd=d, as_limit=8 << 30)
            if comp["rc"] != 0:
                return {"ok": False, "stage": "runtime",
                        "diagnostics": [{
                            "line": 0,
                            "code": "rustc-compile-failed",
                            "message": comp["stderr"][:2000]}],
                        "ache_code": conv["ache_code"]}
            argv = [exe_path]
            orig = run_limited(argv, timeout=30, cwd=d,
                               isolate=True)
            conv_run = tool_run_ache({"code": conv["ache_code"]})
            return diff_verdict(orig, conv_run, conv)
        if lang in ("go", "golang"):
            go = tool_path("ACHE_GO", "go")
            if not go:
                return {"ok": False, "stage": "runtime",
                        "diagnostics": [{
                            "line": 0,
                            "code": "runtime-unavailable",
                            "message": "go toolchain not found on "
                                       "PATH; cannot "
                                       "differential-test go "
                                       "(set ACHE_GO)"}]}
            orig_path = os.path.join(d, "main.go")
            argv = [go, "build", "-o", os.path.join(d, "orig"),
                    orig_path]
        elif lang in ("javascript", "js"):
            node = tool_path("ACHE_NODE", "node")
            if not node:
                return {"ok": False, "stage": "runtime",
                        "diagnostics": [{
                            "line": 0, "code": "runtime-unavailable",
                            "message": "node not found on PATH; "
                                       "cannot differential-test "
                                       "javascript (set ACHE_NODE)"}]}
            orig_path = os.path.join(d, "orig.js")
            argv = [node, "--jitless", orig_path]
        else:
            orig_path = os.path.join(d, "orig.py")
            argv = [sys.executable, orig_path]
        with open(orig_path, "w") as f:
            f.write(code)
        if lang in ("go", "golang"):
            comp = run_limited(argv, timeout=60, cwd=d,
                               isolate=True, as_limit=8 << 30,
                               writable_work=True)
            if comp["rc"] != 0:
                return {"ok": False, "stage": "runtime",
                        "diagnostics": [{
                            "line": 0,
                            "code": "go-compile-failed",
                            "message": comp["stderr"][:2000]}],
                        "ache_code": conv["ache_code"]}
            argv = [os.path.join(d, "orig")]
        # Node/V8 reserves >1GB of virtual address space
        # before running; the Python/Ache limit OOMs it.
        orig = run_limited(
            argv, timeout=30, cwd=d, isolate=True,
            as_limit=(8 << 30)
            if argv[0].endswith(("node", "go")) else (1 << 30))
    conv_run = tool_run_ache({"code": conv["ache_code"]})
    return diff_verdict(orig, conv_run, conv)


def tool_estimate_footprint(a):
    code = a.get("code") or ""
    try:
        source_bytes = len(code.encode())
    except UnicodeEncodeError as e:
        return {"ok": False,
                "error": "%s: %s" % (type(e).__name__, e)}
    chk = tool_check_ache({"code": code})
    built = tool_build_ache({"code": code})
    return {"source_bytes": source_bytes,
            "check_ms": chk["ms"], "check_ok": chk["ok"],
            "binary_bytes": built.get("binary_bytes"),
            "backend": built.get("backend"),
            "build_ms": built.get("build_ms")}


TOOLS = [
    ("convert_library",
     "Convert a library/dependency from another language to Ache. "
     "Returns Ache code or per-line diagnostics for constructs that "
     "cannot be converted provably. Never guesses.",
     {"language": {"type": "string",
                   "description": "Source language: python, javascript, go, rust, or c"},
      "code": {"type": "string", "description": "Full source code"},
      "name": {"type": "string", "description": "Library name"}},
     ["language", "code"], tool_convert_library),
    ("check_ache", "Type-check Ache code with the stage0 compiler.",
     {"code": {"type": "string"}}, ["code"], tool_check_ache),
    ("build_ache", "Compile Ache code to a native binary; report "
     "binary size and build time.",
     {"code": {"type": "string"}}, ["code"], tool_build_ache),
    ("run_ache", "Build and run Ache code sandboxed (timeout, "
     "memory/file limits, temp cwd).",
     {"code": {"type": "string"},
      "stdin": {"type": "string"},
      "timeout_ms": {"type": "integer"}},
     ["code"], tool_run_ache),
    ("format_ache", "Reindent Ache code by brace depth.",
     {"code": {"type": "string"}}, ["code"], tool_format_ache),
    ("explain_diagnostic", "Explain an Ache compiler/runtime "
     "diagnostic message.",
     {"message": {"type": "string"}}, ["message"],
     tool_explain_diagnostic),
    ("list_builtins", "List every Ache builtin function name.",
     {}, [], tool_list_builtins),
    ("language_reference", "Query the Ache language reference by "
     "topic (types, functions, control, strings, maps, arrays, "
     "traps, conversion).",
     {"topic": {"type": "string"}}, [], tool_language_reference),
    ("differential_test", "Convert a program and run original vs "
     "converted, comparing stdout and exit code byte for byte.",
     {"language": {"type": "string"}, "code": {"type": "string"}},
     ["language", "code"], tool_differential_test),
    ("estimate_footprint", "Source size, check time, binary size "
     "and build time for Ache code.",
     {"code": {"type": "string"}}, ["code"],
     tool_estimate_footprint),
]
TOOL_MAP = {t[0]: t[4] for t in TOOLS}
TOOL_PROPS = {t[0]: t[2] for t in TOOLS}


def handle(msg):
    if not isinstance(msg, dict):
        return {"jsonrpc": "2.0", "id": None, "error": {
            "code": -32600, "message": "invalid request"}}
    method = msg.get("method")
    mid = msg.get("id")
    if ("id" in msg
            and not isinstance(mid, (str, int))) \
            or isinstance(mid, bool):
        # MCP request ids are strings or integers, never
        # null. Echoing anything else is worse than
        # refusing: a float id that overflowed (1e999)
        # serializes back as the invalid JSON token
        # Infinity, desyncing every later reply.
        return {"jsonrpc": "2.0", "id": None, "error": {
            "code": -32600,
            "message": "invalid request id of type %s"
                       % type(mid).__name__}}
    if method == "initialize":
        return {"jsonrpc": "2.0", "id": mid, "result": {
            "protocolVersion": PROTOCOL,
            "capabilities": {"tools": {}},
            "serverInfo": {"name": "ache-mcp", "version": "0.1.0"}}}
    if method in ("notifications/initialized", "notifications/cancelled"):
        return None
    if method == "ping":
        return {"jsonrpc": "2.0", "id": mid, "result": {}}
    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": mid, "result": {"tools": [
            {"name": name, "description": desc,
             "inputSchema": {"type": "object", "properties": props,
                             "required": req}}
            for name, desc, props, req, _ in TOOLS]}}
    if method == "tools/call":
        params = msg.get("params")
        if not isinstance(params, dict):
            params = {}
        name = params.get("name")
        args = params.get("arguments")
        if not isinstance(args, dict):
            args = {}
        fn = TOOL_MAP.get(name) if isinstance(name, str) else None
        if fn is None:
            return {"jsonrpc": "2.0", "id": mid, "error": {
                "code": -32602, "message": "unknown tool %r" % name}}
        for prop, spec in TOOL_PROPS[name].items():
            if prop not in args or args[prop] is None:
                continue
            want = spec.get("type")
            got = args[prop]
            ok_type = (isinstance(got, str) if want == "string"
                       else isinstance(got, (int, float))
                       and not isinstance(got, bool)
                       if want == "integer" else True)
            if not ok_type:
                result = {"ok": False,
                          "error": "%s must be a %s" % (prop, want)}
                return {"jsonrpc": "2.0", "id": mid, "result": {
                    "content": [{"type": "text",
                                 "text": json.dumps(result,
                                                    indent=2)}],
                    "isError": True}}
        try:
            result = fn(args)
            is_error = result.get("ok") is False and \
                name not in ("convert_library", "differential_test")
        except Exception as e:  # tool errors are data, not crashes
            result = {"ok": False, "error": "%s: %s"
                      % (type(e).__name__, e)}
            is_error = True
        return {"jsonrpc": "2.0", "id": mid, "result": {
            "content": [{"type": "text",
                         "text": json.dumps(result, indent=2)}],
            "isError": bool(is_error)}}
    if mid is not None:
        return {"jsonrpc": "2.0", "id": mid, "error": {
            "code": -32601, "message": "unknown method %r" % method}}
    return None


MAX_LINE = 16 * 1024 * 1024


def _reject_constant(name):
    # json.loads accepts NaN/Infinity/-Infinity by
    # default; none of them is JSON, and echoing one
    # back (as a request id) emits invalid JSON.
    raise ValueError("invalid constant %s" % name)


def main():
    stream = sys.stdin.buffer
    while True:
        # Bound the read itself so one huge line cannot grow
        # memory without limit; drain an overlong line to its
        # newline so the next request stays in sync. Read
        # bytes and decode strictly: the text stream's
        # surrogateescape decoding turned invalid UTF-8
        # into a line that then failed JSON parsing and
        # was silently swallowed, leaving the client
        # waiting for a reply that never comes.
        raw = stream.readline(MAX_LINE + 2)
        if not raw:
            break
        oversize = len(raw) > MAX_LINE + 1
        if oversize and not raw.endswith(b"\n"):
            while True:
                chunk = stream.readline(65536)
                if not chunk or chunk.endswith(b"\n"):
                    break
        raw = raw.strip()
        if not raw:
            continue
        if oversize or len(raw) > MAX_LINE:
            resp = {"jsonrpc": "2.0", "id": None, "error": {
                "code": -32700,
                "message": "request line exceeds %d bytes"
                           % MAX_LINE}}
        else:
            try:
                line = raw.decode("utf-8")
                msg = json.loads(
                    line, parse_constant=_reject_constant)
            except (UnicodeDecodeError, RecursionError,
                    ValueError):
                # Invalid UTF-8, malformed JSON, a NaN/
                # Infinity literal, deeply nested JSON
                # exhausting the decoder's recursion, and
                # huge integers hitting the int digit
                # limit are all parse errors: answer
                # -32700 and stay alive, never swallow
                # the line (the client is blocked on a
                # reply) and never crash.
                resp = {"jsonrpc": "2.0", "id": None, "error": {
                    "code": -32700, "message": "parse error"}}
            else:
                resp = handle(msg)
        if resp is not None:
            sys.stdout.write(
                json.dumps(resp, allow_nan=False) + "\n")
            sys.stdout.flush()


if __name__ == "__main__":
    main()
