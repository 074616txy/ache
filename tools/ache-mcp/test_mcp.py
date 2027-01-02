#!/usr/bin/env python3
"""End-to-end MCP test: spawn the server, speak JSON-RPC over
stdio, exercise every tool, differential-test the sample libraries.
Exits nonzero on the first failure."""
import json
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
proc = subprocess.Popen(
    [sys.executable, os.path.join(HERE, "server.py")],
    stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
_id = 0


def call(method, params=None):
    global _id
    _id += 1
    proc.stdin.write(json.dumps(
        {"jsonrpc": "2.0", "id": _id, "method": method,
         "params": params or {}}) + "\n")
    proc.stdin.flush()
    line = proc.stdout.readline()
    assert line, "server closed stdout on %s" % method
    resp = json.loads(line)
    assert resp.get("id") == _id, resp
    return resp


def tool(name, args):
    resp = call("tools/call", {"name": name, "arguments": args})
    assert "result" in resp, resp
    return json.loads(resp["result"]["content"][0]["text"])


def main():
    r = call("initialize", {"protocolVersion": "2024-11-05",
                            "capabilities": {},
                            "clientInfo": {"name": "test",
                                           "version": "0"}})
    assert r["result"]["serverInfo"]["name"] == "ache-mcp", r
    proc.stdin.write(json.dumps(
        {"jsonrpc": "2.0", "method": "notifications/initialized"})
        + "\n")
    proc.stdin.flush()

    tools = [t["name"] for t in call("tools/list")["result"]["tools"]]
    want = ["convert_library", "check_ache", "build_ache",
            "run_ache", "format_ache", "explain_diagnostic",
            "list_builtins", "language_reference",
            "differential_test", "estimate_footprint"]
    assert tools == want, tools

    # convert + differential on every sample library
    for sample in ("numtheory", "textstats", "shapes"):
        src = open(os.path.join(HERE, "samples", sample + ".py")).read()
        conv = tool("convert_library",
                    {"language": "python", "code": src,
                     "name": sample})
        assert conv["ok"], (sample, conv)
        assert conv["check"]["ok"], (sample, conv)
        diff = tool("differential_test",
                    {"language": "python", "code": src})
        assert diff["identical"], (sample, diff)
        print("PASS convert+differential %s (%.1fms, %d -> %d bytes)"
              % (sample, conv["convert_ms"], conv["source_bytes"],
                 conv["ache_bytes"]))

    # JavaScript samples: convert + differential against node
    for sample in ("numtheory", "textstats", "arrays"):
        src = open(os.path.join(HERE, "samples", sample + ".js")).read()
        conv = tool("convert_library",
                    {"language": "javascript", "code": src,
                     "name": sample})
        assert conv["ok"], (sample, conv)
        assert conv["check"]["ok"], (sample, conv)
        diff = tool("differential_test",
                    {"language": "javascript", "code": src})
        if diff.get("identical") is not True:
            assert diff["stage"] == "runtime", (sample, diff)
            assert diff["diagnostics"][0]["code"] == \
                "runtime-unavailable", (sample, diff)
        print("PASS convert+differential js/%s (%.1fms, %d -> %d bytes)"
              % (sample, conv["convert_ms"], conv["source_bytes"],
                 conv["ache_bytes"]))

    # JS refusals: loose equality, classes, ambiguous number type
    loose = tool("convert_library", {"language": "js", "code":
                 "function f(x) { return x == 1; }\n"
                 "console.log(f(1));\n"})
    assert not loose["ok"], loose
    assert loose["diagnostics"][0]["code"] == "loose-equality", loose
    cls = tool("convert_library", {"language": "javascript", "code":
               "class P { constructor(x) { this.x = x; } }\n"})
    assert not cls["ok"], cls
    assert cls["diagnostics"][0]["line"] == 1, cls
    amb = tool("convert_library", {"language": "javascript", "code":
               "function double(x) { return x * 2; }\n"})
    assert not amb["ok"], amb
    assert amb["diagnostics"][0]["code"] == "ambiguous-type", amb
    print("PASS js refusal diagnostics")

    # JS adversarial differential: scope shadowing, ** assoc,
    # signed zero, side effects, live for-of, builtin shadowing.
    js_diff = [
        # read-only array params inferred from call sites
        "function sum(xs) { let s = 0; for (const x of xs) "
        "{ s += x; } return s + xs.length; }\n"
        "console.log(sum([1, 2, 3]), sum([]));\n",
        "function j(xs) { return xs.join(\"-\"); }\n"
        "console.log(j([\"a\", \"b\"]));\n",
        "let x = 1;\n{ let x = 2; console.log(x); }\n"
        "console.log(x);\n",
        "let i = 99;\nfor (let i = 0; i < 2; i++) {\n"
        "  console.log(i);\n}\nconsole.log(i);\n",
        "console.log(2 ** 3 ** 2, (-2) ** 2);\n",
        "console.log(-0, 0 / -1, Math.round(-0.5));\n"
        "let z = 0;\nconsole.log(-z, 1 / -z);\n",
        "let c = 0;\nfunction f() { c += 1; return 2.5; }\n"
        "console.log(Number.isInteger(f()), c);\n",
        "const xs = [1, 2];\nconst ys = xs;\n"
        "for (const x of xs) {\n  ys.push(9);\n"
        "  console.log(x);\n  if (xs.length > 4) { break; }\n}\n"
        "console.log(xs.length);\n",
        "let xs = [1, 2, 3];\nfor (const x of xs) {\n"
        "  xs = [9];\n  console.log(x);\n}\n"
        "console.log(xs.length);\n",
        "const xs = [];\nfunction f() { return xs.length; }\n"
        "console.log(f());\nxs.push(1);\nconsole.log(f());\n",
        "function parseInt(s) { return 99; }\n"
        "console.log(parseInt(\"42\"));\n",
        "console.log(\"abc\".charCodeAt(9), "
        "parseFloat(\"Infinity\"));\n",
        "console.log(Math.min(0 / 0, 1), Math.min(3, 1.5), "
        "Math.max(-0, 0));\n",
        "function f() {\n  return\n  5;\n}\nf();\n"
        "console.log(1);\n",
        "let x = 1.0;\nconsole.log(x === 1, x !== 2);\n",
        "function get() { return 1; }\nconsole.log(get());\n",
        # Index assignment at the length appends, as in JS;
        # index/value evaluate once, in order.
        "let xs = [1, 2];\nxs[xs.length] = 3;\n"
        "console.log(xs.length, xs[2]);\nxs[0] = 9;\n"
        "console.log(xs[0], xs.length);\n",
        "const ss = [\"a\"];\nss[ss.length] = \"b\";\n"
        "console.log(ss.length, ss[1]);\n",
        "let c = 0;\nfunction idx() { c += 1; return 2; }\n"
        "function val() { c += 10; return 7; }\n"
        "let xs = [1, 2];\nxs[idx()] = val();\n"
        "console.log(xs.length, xs[2], c);\n",
        "let xs = [];\nxs.push(0);\n"
        "for (let i = 1; i < 4; i++) { xs[xs.length] = i; }\n"
        "console.log(xs.length, xs[3]);\n",
        # Nested ** must not expand the base text
        # exponentially; the base evaluates once.
        "let x = 2;\nconsole.log((x ** 10) ** 2, x ** 3);\n",
        "let c = 0;\nfunction f() { c += 1; return 3; }\n"
        "console.log(f() ** 3, c);\n",
        "let xs = [\"b\", \"a\", \"c\"];\nxs.sort();\n"
        "console.log(xs[0] + xs[2]);\nxs.reverse();\n"
        "console.log(xs[0]);\n",
        # JS string sort is UTF-16 code-unit order: an
        # astral character sorts before U+FFFD.
        "let a = [\"\\uFFFD\", \"\\u{10000}\"];\n"
        "a.sort();\nconsole.log(a[0] === \"\\u{10000}\");\n",
    ]
    for code in js_diff:
        diff = tool("differential_test",
                    {"language": "javascript", "code": code})
        assert diff["identical"], (code, diff)
    print("PASS js adversarial differential")

    # JS refusals for the silent-mistranslation classes above:
    # folding/dropping side effects, printf formats, const
    # reassignment through a function, duplicate declarations,
    # nested split, float indices, heterogeneous pushes.
    js_bad = [
        ("function f(xs) { xs.push(1); return xs.length; }\n"
         "console.log(f([1]));\n", "container-boundary"),
        ("function f(xs) { const ys = xs; ys.push(1); "
         "return 0; }\nconsole.log(f([1]));\n",
         "container-boundary"),
        ("console.log(\"%s %d\", \"a\", 3);\n", "unsupported"),
        ("let c = 0;\nfunction f() { c += 1; return 1; }\n"
         "console.log(f() === \"a\", c);\n", "unsupported"),
        ("let c = 0;\nfunction f() { c += 1; return 0; }\n"
         "const xs = [10];\nxs[f()] += 5;\n", "unsupported"),
        ("const xs = [1];\nfunction f() { xs = [3]; "
         "return xs[0]; }\nconsole.log(f());\n", "const-reassign"),
        ("function f() { let x = 1; let x = 2; return x; }\n"
         "console.log(f());\n", "syntax"),
        ("return 5;\n", "syntax"),
        ("break;\n", "syntax"),
        ("const a = \"\".split(\",\")[0].split(\",\");\n"
         "console.log(a.length);\n", "unsupported"),
        ("let console = 5;\nconsole.log(console);\n",
         "unsupported-method"),
        ("console.log(\"\\u00e9\".length);\n", "unsupported"),
        ("const xs = [1, 2];\nconsole.log(xs[1.5]);\n",
         "ambiguous-type"),
        ("const xs = [1];\nxs.push(\"a\");\n", "ambiguous-type"),
        ("const p = \"\".split(\",\");\nlet n = p.length;\n"
         "console.log(n);\n", "unsupported"),
        ("console.log(-2 ** 2);\n", "syntax"),
        ("if (true) let x = 1;\n", "syntax"),
        ("let xs = [\"b\", \"a\"];\n"
         "let ys = xs.sort();\n", "unsupported"),
        ("let xs = [\"b\", \"a\"];\n"
         "console.log(xs.reverse()[0]);\n", "unsupported"),
        ("[\"b\"].push(\"a\");\n", "unsupported"),
        # Negative index assignment is a property write in JS.
        ("let xs = [1, 2];\nxs[-1] = 3;\n", "unsupported"),
        # A huge integer literal reports int-range, it must not
        # raise out of the tokenizer (Python int digit limit).
        ("console.log(" + "9" * 5000 + ");\n", "int-range"),
    ]
    for code, want_code in js_bad:
        r = tool("convert_library",
                 {"language": "javascript", "code": code})
        assert not r["ok"], (code, r)
        codes = [d["code"] for d in r["diagnostics"]]
        assert want_code in codes, (code, want_code, r)
    print("PASS js adversarial refusals")

    # A sparse index assignment converts but traps at runtime
    # (JS would create holes); it must not silently extend.
    sparse = tool("convert_library",
                  {"language": "javascript",
                   "code": "let xs = [1, 2];\nxs[5] = 3;\n"
                           "console.log(xs.length);\n"})
    assert sparse["ok"], sparse
    ran = tool("run_ache", {"code": sparse["ache_code"]})
    assert ran["rc"] != 0, ran
    print("PASS js sparse index assignment traps")

    # Go samples: convert + run against pinned expected output.
    # No Go toolchain is assumed; differential_test must then
    # report runtime-unavailable instead of faking a pass.
    go_expected = {
        "numtheory": "21\ntrue false\n343\n-3\n-1\n3.5 2\n",
        "textstats": "4\nACHE!\nsmall\nthe\n"
                     "6 words, top: three\nbaNAna baNANA\n"
                     "xxx true true\n",
        "arrays": "banana,fig,pear\n2 100 3\n121\n"
                  "banana;fig;pear;\nbanana 1\nfig 2\npear 3\n"
                  "12\n48\n7\n",
    }
    for sample, want_out in go_expected.items():
        src = open(os.path.join(HERE, "samples",
                                sample + ".go")).read()
        conv = tool("convert_library",
                    {"language": "go", "code": src,
                     "name": sample})
        assert conv["ok"], (sample, conv)
        assert conv["check"]["ok"], (sample, conv)
        ran = tool("run_ache", {"code": conv["ache_code"]})
        assert ran["rc"] == 0 and ran["stdout"] == want_out, \
            (sample, ran)
        diff = tool("differential_test",
                    {"language": "go", "code": src})
        if diff.get("identical") is not True:
            assert diff["stage"] == "runtime", (sample, diff)
            assert diff["diagnostics"][0]["code"] == \
                "runtime-unavailable", (sample, diff)
        print("PASS convert+run go/%s (%.1fms, %d -> %d bytes)"
              % (sample, conv["convert_ms"], conv["source_bytes"],
                 conv["ache_bytes"]))

    # Go refusals: goroutines, multiple returns, map order,
    # pointers, interfaces.
    go_bad = [
        ("package main\nfunc f(xs []int) int { xs[0]++; "
         "return xs[0] }\nfunc main() {}\n",
         "container-boundary"),
        ("package main\nfunc main() { go f() }\n"
         "func f() {}\n", "unsupported"),
        ("package main\nfunc f() (int, int) { return 1, 2 }\n"
         "func main() {}\n", "multiple-returns"),
        ("package main\nimport \"fmt\"\nfunc main() {\n"
         " m := map[string]int{\"a\": 1}\n"
         " for k, v := range m { fmt.Println(k, v) }\n}\n",
         "map-order"),
        ("package main\nfunc f(p *int) {}\n"
         "func main() {}\n", "unsupported-type"),
        ("package main\ntype I interface{ M() }\n"
         "func main() {}\n", "unsupported-type"),
    ]
    for code, want_code in go_bad:
        r = tool("convert_library",
                 {"language": "golang", "code": code})
        assert not r["ok"], r
        codes = [d["code"] for d in r["diagnostics"]]
        assert want_code in codes, (want_code, r)
    print("PASS go refusal diagnostics")

    # Go regression programs: each pins a class of silent
    # mistranslation (init never called, scope leaks, byte
    # width, evaluation order, range snapshot, printf
    # rounding, string edge cases) to its Go output.
    go_regressions = [
        ("readonly-slice-param",
         "package main\nimport \"fmt\"\n"
         "func sum(xs []int) int { s := 0; "
         "for _, x := range xs { s += x }; return s }\n"
         "func first(xs []string) string { return xs[0] }\n"
         "func main() { fmt.Println(sum([]int{1, 2, 3}), "
         "first([]string{\"a\"})) }\n", "6 a\n"),
        ("init-scope-order",
         "package main\nimport \"fmt\"\n"
         "func init() { fmt.Println(\"init1\") }\n"
         "func init() { fmt.Println(\"init2\") }\n"
         "func f() int { fmt.Println(\"f\"); return 1 }\n"
         "func idx() int { fmt.Println(\"idx\"); return 0 }\n"
         "func val() int { fmt.Println(\"val\"); return 9 }\n"
         "type R struct { W int; H int }\n"
         "var xs = []int{1, 2}\n"
         "func grow() { xs = append(xs, 9) }\n"
         "func main() {\n"
         " x := 1\n"
         " if x := 2; x > 0 { fmt.Println(x) }\n"
         " fmt.Println(x)\n"
         " for i := 0; i < 1; i++ { fmt.Println(i) }\n"
         " i := 99\n"
         " { x := 3; fmt.Println(x) }\n"
         " fmt.Println(x, i)\n"
         " _ = f()\n"
         " _, y := f(), 2\n"
         " fmt.Println(y)\n"
         " a := 1; b := 2\n"
         " { a, b := b, a; fmt.Println(a, b) }\n"
         " fmt.Println(a, b)\n"
         " ys := []int{1}\n"
         " ys[idx()] = val()\n"
         " ys[idx()] += 10\n"
         " fmt.Println(ys[0])\n"
         " r := R{H: val(), W: f()}\n"
         " fmt.Println(r.W, r.H)\n"
         " for _, v := range xs { grow(); fmt.Println(v) }\n"
         " fmt.Println(len(xs))\n"
         " last := 0\n"
         " for _, last = range xs { }\n"
         " fmt.Println(last)\n"
         " for i, r := range \"a\\u00e9 b\" {\n"
         "  fmt.Println(i, r)\n }\n"
         "}\n",
         "init1\ninit2\n2\n1\n0\n3\n1 99\nf\nf\n2\n2 1\n1 2\n"
         "idx\nval\nidx\n19\nval\nf\n1 9\n1\n2\n4\n9\n"
         "0 97\n1 233\n3 32\n4 98\n"),
        ("byte-printf-strings",
         "package main\n"
         "import (\"fmt\"; \"strings\")\n"
         "func capv() int { fmt.Println(\"cap\"); return 5 }\n"
         "func main() {\n"
         " var b byte = 200\n"
         " b += 100\n"
         " n := 300\n"
         " var r rune = 2147483647\n"
         " r++\n"
         " fmt.Println(b, byte(n), r)\n"
         " fmt.Println(int(1234567.0), int(1e18), int(-0.5))\n"
         " x := 7.0; x /= 2.0\n"
         " y := -9223372036854775807 - 1\n"
         " fmt.Println(x, y%-1, y/-1)\n"
         " made := make([]int, 2, capv())\n"
         " fmt.Println(len(made))\n"
         " print := 1; print_v := 2\n"
         " fmt.Println(print + print_v)\n"
         " fmt.Println(len(strings.Split(\"\", \",\")),\n"
         "  len(strings.Split(\"abc\", \"\")))\n"
         " fmt.Println(strings.ReplaceAll(\"aaa\", \"\", \"-\"),\n"
         "  strings.Replace(\"aaa\", \"\", \"-\", 2))\n"
         " fmt.Println(len(strings.TrimSpace(\n"
         "  \"\\u00a0hi\\u2003\")),\n"
         "  len(strings.Fields(\"a\\u00a0b\\u3000c\")))\n"
         " s := \"\\xff\\x80A\"\n"
         " fmt.Println(len(s), s[0], s[1], s[2])\n"
         " fmt.Printf(\"%.2f %.2f %.0f %.0f %.20f %.1f\\n\",\n"
         "  2.675, 0.125, 2.5, 3.5, 0.1, 1.15)\n"
         " fmt.Printf(\"%q\\n\", \"a\\tb\\x01c\")\n"
         "}\n",
         "44 44 -2147483648\n"
         "1234567 1000000000000000000 0\n"
         "3.5 0 -9223372036854775808\n"
         "cap\n2\n3\n1 3\n-a-a-a- -a-aa\n2 3\n3 255 128 65\n"
         "2.67 0.12 2 4 0.10000000000000000555 1.1\n"
         "\"a\\tb\\x01c\"\n"),
        ("builder-bytes-map",
         "package main\n"
         "import (\"fmt\"; \"strings\"; \"sort\"; \"math\")\n"
         "func key() string { fmt.Println(\"key\"); return \"a\" }\n"
         "func main() {\n"
         " var b strings.Builder\n"
         " b.WriteString(\"hi\")\n"
         " b.WriteByte(33)\n"
         " b.WriteRune(233)\n"
         " fmt.Println(b.String(), b.Len())\n"
         " bs := []byte(\"abc\")\n"
         " bs[0] = 122\n"
         " fmt.Println(string(bs), len(bs))\n"
         " rs := []rune(\"a\\u00e9\")\n"
         " fmt.Println(len(rs), rs[1], string(rs))\n"
         " xs := []int{3, 1, 2}\n"
         " sort.Ints(xs)\n"
         " fmt.Println(xs[0], xs[2], math.Abs(-2),\n"
         "  math.Max(1, 2.5))\n"
         " m := map[string]int{\"a\": 5}\n"
         " v, ok := m[key()]\n"
         " fmt.Println(v, ok)\n"
         " delete(m, \"a\")\n"
         " fmt.Println(len(m), m[\"a\"])\n"
         "}\n",
         "hi!\u00e9 5\nzbc 3\n2 233 a\u00e9\n1 3 2 2.5\n"
         "key\n5 true\n0 0\n"),
        # Slice aliasing: element writes are shared, but
        # once the alias is rebound (or its scope ends)
        # append/truncate convert again.
        ("slice-alias-element-write",
         "package main\nimport \"fmt\"\n"
         "func main() {\n"
         " a := []int{1, 2}\n"
         " b := a\n"
         " a[0] = 9\n"
         " fmt.Println(b[0], len(b))\n"
         " b = []int{7}\n"
         " a = append(a, 3)\n"
         " fmt.Println(len(a), len(b))\n"
         " if true { c := a; fmt.Println(len(c)) }\n"
         " a = a[:1]\n"
         " fmt.Println(len(a))\n"
         "}\n",
         "9 2\n3 1\n3\n1\n"),
        # Untyped constant arithmetic is exact in Go, not
        # int64/float64 arithmetic; typed constants adapt
        # from the exact value; unary minus flips signed
        # zero.
        ("const-exact-negzero",
         "package main\nimport \"fmt\"\n"
         "const d int = 3.0\n"
         "const e float64 = 0.1 + 0.2\n"
         "func main() {\n"
         " x := 0.0\n"
         " fmt.Println(1.0/3.0, 0.1+0.2 == 0.3, d, e == 0.3)\n"
         " fmt.Println(1.0/(-x))\n"
         " y := -0.0\n"
         " fmt.Println(1.0/y)\n"
         " var f float64 = 1 << 70\n"
         " fmt.Println(f > 0)\n"
         " const c = 0.1\n"
         " fmt.Println(c + 0.2 == 0.3)\n"
         "}\n",
         "0.3333333333333333 true 3 true\n-Inf\n-Inf\n"
         "true\ntrue\n"),
        ("short-circuit-plain",
         "package main\nimport \"fmt\"\n"
         "var g int\n"
         "func inc() bool { g++; return true }\n"
         "func main() { fmt.Println(false && inc(), "
         "true || inc(), g) }\n",
         "false true 0\n"),
        # Method mangling S.Get -> S_Get must not collide
        # with a package func S_Get or another method.
        ("method-name-collision",
         "package main\nimport \"fmt\"\n"
         "type S struct { x int }\n"
         "func (s S) Get() int { return s.x }\n"
         "func S_Get() int { return 9 }\n"
         "type A_B struct { x int }\n"
         "func (a A_B) C() int { return a.x }\n"
         "type A struct { x int }\n"
         "func (a A) B_C() int { return a.x + 10 }\n"
         "func main() { s := S{x: 1}\n"
         " fmt.Println(s.Get(), S_Get(), A_B{x: 1}.C(), "
         "A{x: 2}.B_C()) }\n",
         "1 9 1 12\n"),
        # Simultaneous assignment of containers: the temps
        # must bind mutably in Ache without copy() breaking
        # Go's backing-array/map aliasing.
        ("multi-container-swap",
         "package main\nimport (\"fmt\"; \"strings\")\n"
         "var g, h = []int{5}, []int{6}\n"
         "func main() {\n"
         " a := []int{1}; b := []int{2}; c := b\n"
         " a, b = b, a\n"
         " a[0] = 9\n"
         " fmt.Println(c[0], b[0], len(a), g[0], h[0])\n"
         " m := map[string]int{\"x\": 1}\n"
         " n := map[string]int{\"x\": 2}\n"
         " m, n = n, m\n"
         " m[\"x\"] = 7\n"
         " fmt.Println(m[\"x\"], n[\"x\"])\n"
         " p, q := strings.Split(\"x,y\", \",\"),"
         " []string{\"z\"}\n"
         " fmt.Println(p[1], q[0])\n"
         " var r, s = []string{\"r\"}, []string{\"s\"}\n"
         " r, s = s, r\n"
         " fmt.Println(r[0], s[0])\n"
         "}\n",
         "9 1 1 5 6\n7 1\ny z\ns r\n"),
    ]
    for name, src, want_out in go_regressions:
        conv = tool("convert_library",
                    {"language": "go", "code": src,
                     "name": name})
        assert conv["ok"], (name, conv)
        assert conv["check"]["ok"], (name, conv)
        ran = tool("run_ache", {"code": conv["ache_code"]})
        assert ran["rc"] == 0 and ran["stdout"] == want_out, \
            (name, ran)
        print("PASS go regression %s" % name)

    # Go refusals for the same classes: fake/unused imports,
    # printf precision, constant overflow, explicit init,
    # hoist reordering, ranging over a slice being appended.
    go_bad2 = [
        ("package main\nimport \"example.com/fmt\"\n"
         "func main() { fmt.Println(1) }\n",
         "unsupported-import"),
        ("package main\nimport (\"fmt\"; \"strings\")\n"
         "func main() { fmt.Println(1) }\n", "unused-import"),
        ("package main\nimport \"fmt\"\n"
         "func main() { fmt.Printf(\"%.3g\\n\", 123456.0) }\n",
         "unsupported"),
        ("package main\nimport \"fmt\"\n"
         "func main() { fmt.Printf(\"%.5d\\n\", 3) }\n",
         "unsupported"),
        ("package main\nimport \"fmt\"\n"
         "func main() { fmt.Println(byte(300)) }\n",
         "const-overflow"),
        ("package main\nfunc init() {}\n"
         "func main() { init() }\n", "unsupported"),
        ("package main\nimport \"fmt\"\n"
         "func f() int { return 1 }\n"
         "func main() {\n"
         " fmt.Println(f() + len(make([]int, 2))) }\n",
         "evaluation-order"),
        ("package main\nimport \"fmt\"\n"
         "func main() {\n"
         " xs := []int{1}\n"
         " for _, x := range xs {\n"
         "  xs = append(xs, 2); fmt.Println(x) } }\n",
         "unsupported"),
        ("package main\nfunc main() { fmt.Println(1) }\n",
         "unsupported-import"),
        ("package main\nimport \"fmt\"\n"
         "func main() { xs := make([]int, 2, 4)\n"
         " ys := append(xs, 3); fmt.Println(ys[2]) }\n",
         "unsupported"),
        # Append/truncate through a slice alias would
        # change the alias's length in Ache only.
        ("package main\nimport \"fmt\"\n"
         "func main() { a := []int{1, 2}; b := a\n"
         " a = append(a, 3); fmt.Println(len(a), len(b)) }\n",
         "unsupported"),
        ("package main\nimport \"fmt\"\n"
         "func main() { a := []int{1, 2, 3}; b := a\n"
         " a = a[:1]; fmt.Println(len(a), len(b), b[2]) }\n",
         "unsupported"),
        ("package main\nimport \"fmt\"\n"
         "var g = []int{1, 2}\n"
         "func grow() { g = append(g, 3) }\n"
         "func main() { b := g; grow()\n"
         " fmt.Println(len(b)) }\n",
         "unsupported"),
        ("package main\nimport \"fmt\"\n"
         "func main() { a := []int{1, 2}; b := a\n"
         " if len(a) > 9 { b = []int{7} }\n"
         " a = append(a, 3); fmt.Println(len(b)) }\n",
         "unsupported"),
        # A constant that overflows its inferred/default
        # type is a compile error in Go, not a silent 0.
        ("package main\nimport \"fmt\"\n"
         "func main() { x := 1 << 70; fmt.Println(x) }\n",
         "const-overflow"),
        ("package main\nimport \"fmt\"\n"
         "func main() { var f float64 = 1e999\n"
         " fmt.Println(f) }\n",
         "const-overflow"),
        ("package main\nimport \"fmt\"\n"
         "func main() { x := 1.0; x += 1e999\n"
         " fmt.Println(x) }\n",
         "const-overflow"),
        # A call that can mutate/rebind a package-level
        # container while Go has captured its header (append
        # values, index assignment RHS, map key/value, Join
        # separator) would diverge in Ache.
        ("package main\nimport \"fmt\"\n"
         "var a = []int{1}\n"
         "func v() int { a = append(a, 99); return 2 }\n"
         "func main() { a = append(a, v())\n"
         " fmt.Println(len(a)) }\n",
         "unsupported"),
        ("package main\nimport \"fmt\"\n"
         "var a = []int{1}\n"
         "func v() int { a = []int{9, 9}; return 2 }\n"
         "func main() { a[0] = v(); fmt.Println(a[0]) }\n",
         "unsupported"),
        # A hoisted construct after an inline short-circuit
        # call would jump ahead of it and reverse order.
        ("package main\nimport \"fmt\"\n"
         "var g int\n"
         "func inc() bool { g++; return true }\n"
         "func inc2() int { g += 10; return g }\n"
         "func main() { fmt.Println(true && inc(), "
         "len(make([]int, inc2())), g) }\n",
         "evaluation-order"),
        # A nil map write panics in Go; map_new() would
        # silently accept it.
        ("package main\nimport \"fmt\"\n"
         "func main() { var m map[string]int\n"
         " m[\"x\"] = 1; fmt.Println(m[\"x\"]) }\n",
         "unsupported"),
        ("package main\nimport \"fmt\"\n"
         "var m map[string]int\n"
         "func main() { fmt.Println(len(m)) }\n",
         "unsupported"),
        ("package main\nimport \"fmt\"\n"
         "var m = make(map[string]int)\n"
         "func v() int { m = make(map[string]int); return 2 }\n"
         "func main() { m[\"x\"] = v()\n"
         " fmt.Println(m[\"x\"]) }\n",
         "unsupported"),
        ("package main\nimport (\"fmt\"; \"strings\")\n"
         "var a = []string{\"x\", \"y\"}\n"
         "func v() string { a = a[:1]; return \"-\" }\n"
         "func main() { fmt.Println(strings.Join(a, v())) }\n",
         "unsupported"),
        # A hoisted construct on the right of && / || would
        # run before the statement, unconditionally, where
        # Go short-circuits it.
        ("package main\nimport \"fmt\"\n"
         "var g int\n"
         "func inc() int { g++; return g }\n"
         "func F() bool { return false && "
         "len(make([]int, inc())) > 0 }\n"
         "func main() { fmt.Println(F(), g) }\n",
         "unsupported"),
        ("package main\nimport \"fmt\"\n"
         "var g int\n"
         "func inc() int { g++; return g }\n"
         "func F() bool { return true || "
         "len(map[string]int{\"x\": inc()}) > 0 }\n"
         "func main() { fmt.Println(F(), g) }\n",
         "unsupported"),
    ]
    for code, want_code in go_bad2:
        r = tool("convert_library",
                 {"language": "go", "code": code})
        assert not r["ok"], r
        codes = [d["code"] for d in r["diagnostics"]]
        assert want_code in codes, (want_code, r)
    print("PASS go regression refusals")


    # Rust samples: convert + run against pinned expected
    # output. No rustc is assumed; differential_test must then
    # report runtime-unavailable instead of faking a pass.
    rust_expected = {
        "fib": "6765\n0 1 1 2 3 5 8 13 21 34\n21\n"
               "true false\n343\n-3\n-1\n",
        "vecstats": "8\n137\n-3 100\n17.125\n3 112\n"
                    "-3 7 100\n-3,2,5,7,7,9,10,100\n"
                    "100 7\ntrue\n",
        "wordcount": "bird 1\ncat 2\ndog 1\nthe 3\n"
                     "4 distinct, 7 total\n2 0\n"
                     "true false\nthe\n",
        "counter": "13\n20\ntrue\n40\n11 20\n",
        "shapes": "12.56636\n9\n0\ncircle square point\n"
                  "perfect\nsomewhere in between\n"
                  "true false\n",
        "textproc": "HELLO, ACHE!\n4\nsmall\n"
                    "6 words, first: one\nbaNAna baNANA\n"
                    "xxx true true true\nache-is-here\n"
                    "ache 9\n",
        "floatfmt": "3.5\n2\n0.30000000000000004\n"
                    "3.14 3.142\n0.6667 2.00\n"
                    "100000000000000000000\n0.0000001\n"
                    "-0 -0.00\ninf -inf NaN\n1.414214\n"
                    "2.5 2 3\n7 -7\n",
        "loops": "odd even\n385\n0 3 6 9 12 15 18\n8 64\n"
                 "735\n13 thirteen\n15\n",
    }
    for sample, want_out in rust_expected.items():
        src = open(os.path.join(HERE, "samples",
                                sample + ".rs")).read()
        conv = tool("convert_library",
                    {"language": "rust", "code": src,
                     "name": sample})
        assert conv["ok"], (sample, conv)
        assert conv["check"]["ok"], (sample, conv)
        ran = tool("run_ache", {"code": conv["ache_code"]})
        assert ran["rc"] == 0 and ran["stdout"] == want_out, \
            (sample, ran)
        diff = tool("differential_test",
                    {"language": "rust", "code": src})
        if diff.get("identical") is not True:
            assert diff["stage"] == "runtime", (sample, diff)
            assert diff["diagnostics"][0]["code"] == \
                "runtime-unavailable", (sample, diff)
        print("PASS convert+run rust/%s (%.1fms, %d -> %d bytes)"
              % (sample, conv["convert_ms"], conv["source_bytes"],
                 conv["ache_bytes"]))

    # Rust refusals: traits, generics, lifetimes, container
    # boundary, narrow ints, reference params, tuple returns,
    # closures, map order, match guards, Debug format, threads,
    # print! without a newline, checked arithmetic.
    rust_bad = [
        ("fn f(xs: &mut [i64]) -> i64 { xs[0] }\n"
         "fn main() {}\n", "container-boundary", 1),
        ("fn f(xs: &[i64]) -> i64 { xs.sort(); xs[0] }\n"
         "fn main() {}\n", "container-boundary", 1),
        ("fn main() { let mut x: usize = 5; x += 1; }\n",
         "unsupported", 1),
        ("fn main() { let xs = [1, 2, 3]; let n = xs.len();\n"
         "    println!(\"{}\", n - 5); }\n", "unsupported", 2),
        ("trait Shape {\n    fn area(&self) -> f64;\n}\n"
         "fn main() {}\n", "unsupported-type", 1),
        ("fn id<T>(x: T) -> T { x }\nfn main() {}\n",
         "unsupported", 1),
        ("fn first<'a>(s: &'a str) -> &'a str { s }\n"
         "fn main() {}\n", "unsupported", 1),
        ("fn sum(xs: Vec<i64>) -> i64 { 0 }\n"
         "fn main() {}\n", "container-boundary", 1),
        ("fn f(x: i32) -> i32 { x }\nfn main() {}\n",
         "unsupported-type", 1),
        ("fn bump(p: &mut i64) { *p += 1; }\n"
         "fn main() {}\n", "unsupported-type", 1),
        ("fn pair() -> (i64, i64) { (1, 2) }\n"
         "fn main() {}\n", "multiple-returns", 1),
        ("fn main() {\n    let f = |x: i64| x + 1;\n"
         "    println!(\"{}\", f(1));\n}\n", "unsupported", 2),
        ("use std::collections::HashMap;\nfn main() {\n"
         "    let mut counts = HashMap::new();\n"
         "    counts.insert(\"a\".to_string(), 1);\n"
         "    for (k, v) in &counts {\n"
         "        println!(\"{} {}\", k, v);\n    }\n}\n",
         "map-order", 5),
        ("fn label(n: i64) -> i64 {\n    match n {\n"
         "        x if x > 0 => 1,\n        _ => 0,\n"
         "    }\n}\nfn main() {}\n", "unsupported", 3),
        ("fn main() {\n    let xs = vec![1, 2];\n"
         "    println!(\"{:?}\", xs);\n}\n",
         "unsupported", 3),
        ("fn main() {\n"
         "    let h = std::thread::spawn(|| 1);\n"
         "    println!(\"{}\", h.join().unwrap());\n}\n",
         "unsupported", 2),
        ("fn main() {\n    print!(\"hi\");\n}\n",
         "unsupported", 2),
        ("fn main() {\n    let x: i64 = 1;\n"
         "    println!(\"{:?}\", x.checked_add(1));\n}\n",
         "unsupported", 3),
        # cfg on a statement must not be swallowed
        ("fn main() {\n    #[cfg(any())]\n"
         "    println!(\"no\");\n}\n", "unsupported", 2),
        # char values have no Ache equivalent
        ("fn main() { println!(\"{}\", 'a'); }\n",
         "unsupported-type", 1),
        # generated helper name collision
        ("fn rs_div(a: i64, b: i64) -> i64 { 99 }\n"
         "fn main() { println!(\"{}\", 10 / 2); }\n",
         "reserved-name", 1),
        # enum arm mutating a captured variable
        ("enum E { A(i64), B }\nfn main() {\n"
         "    let mut s = String::from(\"x\");\n"
         "    match E::A(2) {\n"
         "        E::A(n) => { s.push_str(\"y\"); }\n"
         "        E::B => {}\n    }\n}\n", "unsupported", 5),
        # byte strings are not &str
        ("fn main() { let x = b\"hi\"; }\n", "unsupported", 1),
    ]
    for code, want_code, want_line in rust_bad:
        r = tool("convert_library",
                 {"language": "rs", "code": code})
        assert not r["ok"], r
        assert any(d["code"] == want_code
                   and d["line"] == want_line
                   for d in r["diagnostics"]), \
            (want_code, want_line, r)
    print("PASS rust refusal diagnostics")

    # Rust silent-mistranslation regressions: each case was
    # verified against rustc -O overflow-checks=off; the
    # converted program must produce the same stdout and
    # exit code (101 for Rust panics).
    rust_cases = [
        ("fn sum(xs: &[i64]) -> i64 { let mut s = 0; "
         "for x in xs { s += x; } s }\n"
         "fn main() { let v = vec![1, 2, 3]; "
         "println!(\"{}\", sum(&v)); }", "6\n", 0),
        ("fn first(xs: &[String]) -> i64 { xs.len() as i64 }\n"
         "fn main() { let v = vec![String::from(\"a\")]; "
         "println!(\"{}\", first(&v)); }", "1\n", 0),
        # bare-block shadowing must not leak
        ("fn main() { let x = 1; { let x = 2; "
         "println!(\"{}\", x); } println!(\"{}\", x); }",
         "2\n1\n", 0),
        # user variable colliding with converter temporaries
        ("fn main() { let rs_t1 = 99; let v = vec![1, 2]; "
         "println!(\"{} {}\", rs_t1, v.contains(&2)); }",
         "99 true\n", 0),
        # bool &= / |= are eager, not short-circuit
        ("fn s() -> bool { println!(\"s\"); true }\n"
         "fn main() { let mut b = false; b &= s(); "
         "println!(\"{}\", b); let mut c = true; c |= s(); "
         "println!(\"{}\", c); }",
         "s\nfalse\ns\ntrue\n", 0),
        # hoisted RHS of && / || runs only when reached
        ("fn main() { let v = vec![1]; "
         "println!(\"{}\", false && v.contains(&1)); "
         "println!(\"{}\", true || v.contains(&1)); }",
         "false\ntrue\n", 0),
        # nested control expression keeps earlier hoists
        ("fn main() { let v = vec![1, 2]; "
         "let y = v.contains(&2) as i64 + "
         "(if true { 5 } else { 6 }); println!(\"{}\", y); }",
         "6\n", 0),
        # powi negative exponent; abs of -0.0
        ("fn main() { println!(\"{}\", 2.0_f64.powi(-2)); "
         "println!(\"{}\", (-0.0_f64).abs()); }",
         "0.25\n0\n", 0),
        # zero-padded / signed format, reused positional arg
        ("fn f() -> i64 { println!(\"f\"); 7 }\n"
         "fn main() { println!(\"{:05} {:05} {:+05}\", "
         "42, -42, 42); println!(\"{1} {0} {1}\", 10, f()); }",
         "00042 -0042 +0042\nf\n7 10 7\n", 0),
        # scalar match with unit arms as a statement
        ("fn main() { match 1 { 1 => println!(\"one\"), "
         "_ => println!(\"other\"), } println!(\"after\"); }",
         "one\nafter\n", 0),
        # &mut self method ending in a unit if
        ("struct C { v: i64 }\nimpl C {\n"
         "    fn f(&mut self) { self.v += 1; "
         "if self.v > 0 { println!(\"pos\"); } }\n}\n"
         "fn main() { let mut c = C { v: 0 }; c.f(); "
         "println!(\"{}\", c.v); }",
         "pos\n1\n", 0),
        # with_capacity argument is evaluated
        ("fn f() -> i64 { println!(\"cap\"); 3 }\n"
         "fn main() { let v: Vec<i64> = "
         "Vec::with_capacity(f() as usize); "
         "println!(\"{}\", v.len()); }",
         "cap\n0\n", 0),
        # expect panics with its message
        ("use std::collections::HashMap;\n"
         "fn main() { let m: HashMap<String, i64> = "
         "HashMap::new(); "
         "println!(\"{}\", m.get(\"x\").copied()"
         ".expect(\"missing!\")); }",
         "", 101),
        # rev/step_by in both orders
        ("fn main() { for i in (0..10).step_by(3).rev() "
         "{ println!(\"{}\", i); } "
         "for i in (0..10).rev().step_by(3) "
         "{ println!(\"{}\", i); } }",
         "9\n6\n3\n0\n9\n6\n3\n0\n", 0),
        # range endpoints at i64 extremes
        ("fn main() { for i in (i64::MIN..=i64::MIN + 2).rev() "
         "{ println!(\"{}\", i); } }",
         "-9223372036854775806\n-9223372036854775807\n"
         "-9223372036854775808\n", 0),
        # empty split separator / empty replace pattern
        ("fn main() { let v: Vec<&str> = "
         "\"abc\".split(\"\").collect(); "
         "println!(\"{} {}\", v.len(), v.join(\"|\")); "
         "println!(\"{}\", \"abc\".replace(\"\", \"-\")); "
         "let w: Vec<&str> = \"\".split(\",\").collect(); "
         "println!(\"{}\", w.len()); }",
         "5 |a|b|c|\n-a-b-c-\n1\n", 0),
        # unicode case mapping and whitespace trim
        ("fn main() { println!(\"{}\", "
         "\"ßé\".to_uppercase()); "
         "println!(\"{}\", \"İ\".to_lowercase()); "
         "println!(\"[{}]\", \"\\u{a0}hi\\u{a0}\".trim()); }",
         "SSÉ\ni̇\n[hi]\n", 0),
        # entry: RHS, key, default order; each evaluated once
        ("use std::collections::HashMap;\n"
         "fn k() -> String { println!(\"k\"); "
         "\"a\".to_string() }\n"
         "fn v() -> i64 { println!(\"v\"); 1 }\n"
         "fn g() -> i64 { println!(\"g\"); 5 }\n"
         "fn main() { let mut m: HashMap<String, i64> = "
         "HashMap::new(); *m.entry(k()).or_insert(v()) += g(); "
         "println!(\"{}\", m[\"a\"]); }",
         "g\nk\nv\n6\n", 0),
        # get/contains arguments evaluated once
        ("fn i() -> i64 { println!(\"i\"); 0 }\n"
         "fn main() { let v = vec![10, 20]; "
         "println!(\"{}\", v.get(i() as usize).copied()"
         ".unwrap_or(99)); "
         "println!(\"{}\", v.contains(&i())); }",
         "i\n10\ni\nfalse\n", 0),
        # struct update base evaluated once, after fields
        ("struct P { a: i64, b: i64, c: i64 }\n"
         "fn base() -> P { println!(\"base\"); "
         "P { a: 1, b: 2, c: 3 } }\n"
         "fn f() -> i64 { println!(\"f\"); 9 }\n"
         "fn main() { let p = P { a: f(), ..base() }; "
         "println!(\"{} {} {}\", p.a, p.b, p.c); }",
         "f\nbase\n9 2 3\n", 0),
        # assignment RHS before place index
        ("fn i() -> i64 { println!(\"i\"); 0 }\n"
         "fn g() -> i64 { println!(\"g\"); 5 }\n"
         "fn main() { let mut v = vec![1, 2]; "
         "v[i() as usize] += g(); println!(\"{}\", v[0]); }",
         "g\ni\n6\n", 0),
        # vec repeat element evaluated once
        ("fn f() -> i64 { println!(\"f\"); 7 }\n"
         "fn main() { let v = vec![f(); 3]; "
         "println!(\"{} {}\", v.len(), v[0]); }",
         "f\n3 7\n", 0),
        # match binder does not clobber the outer binding
        ("fn main() { let x = 9; "
         "let y = match 5 { x => x + 1 }; "
         "println!(\"{} {}\", x, y); }",
         "9 6\n", 0),
        # index out of bounds panics with exit 101
        ("fn main() { let v = vec![1, 2]; "
         "println!(\"{}\", v[5]); }",
         "", 101),
        # fixed arrays are Copy: binding/assigning copies,
        # it does not alias like a Vec move
        ("fn main() { let a = [1, 2, 3]; let mut b = a; "
         "b[0] = 9; println!(\"{} {}\", a[0], b[0]); }",
         "1 9\n", 0),
        ("fn main() { let a = [1, 2, 3]; "
         "let mut b = [0, 0, 0]; b = a; b[0] = 9; "
         "println!(\"{} {}\", a[0], b[0]); }",
         "1 9\n", 0),
        # dereferencing a reference to an array copies;
        # binding the reference itself aliases
        ("fn main() { let a = [1, 2, 3]; let r = &a; "
         "let mut b = *r; b[0] = 9; "
         "println!(\"{} {}\", a[0], b[0]); }",
         "1 9\n", 0),
        ("fn main() { let a = [1, 2, 3]; let r = &a; "
         "let s = r; let mut b = *s; b[0] = 9; "
         "println!(\"{} {}\", a[0], b[0]); }",
         "1 9\n", 0),
        ("fn main() { let a = [1, 2, 3]; let mut b = *&a; "
         "b[0] = 9; println!(\"{} {}\", a[0], b[0]); }",
         "1 9\n", 0),
        ("fn main() { let a = [1, 2, 3]; let r = &a; "
         "let mut b = if true { *r } else { a }; "
         "b[0] = 9; println!(\"{} {}\", a[0], b[0]); }",
         "1 9\n", 0),
        ("fn main() { let a = [\"x\", \"y\"]; let mut b = a; "
         "b[0] = \"z\"; println!(\"{} {}\", a[0], b[0]); }",
         "x z\n", 0),
        ("fn main() { let a = [7; 3]; let mut b = a; "
         "b[0] = 9; println!(\"{} {}\", a[0], b[0]); }",
         "7 9\n", 0),
        # sort() still mutates the array itself
        ("fn main() { let mut a = [3, 1, 2]; a.sort(); "
         "println!(\"{} {} {}\", a[0], a[1], a[2]); }",
         "1 2 3\n", 0),
    ]
    for code, want_out, want_rc in rust_cases:
        conv = tool("convert_library",
                    {"language": "rust", "code": code})
        assert conv["ok"], (code, conv)
        ran = tool("run_ache", {"code": conv["ache_code"]})
        assert ran["rc"] == want_rc and \
            ran["stdout"] == want_out, (code, ran)
    print("PASS rust mistranslation regressions")

    # Rust tier-1 silent-mistranslation fixes: constant
    # patterns, eval-order snapshots, chained &mut
    # builders, usize aliases, brace macros, unicode case
    # blocks, HashMap key order, huge capacities, and
    # unicode identifiers.
    rust_bad2 = [
        # Vec-only methods on a fixed array refuse
        ("fn main() { let mut a = [1, 2, 3]; a.push(4); }\n",
         "unsupported"),
        ("fn main() { let a = [1, 2, 3]; let r = &a; "
         "r.push(4); }\n", "unsupported"),
        # usize copied to another name is still usize
        ("fn main() { let xs = [1, 2, 3]; let n = xs.len(); "
         "let m = n; println!(\"{}\", m - 5); }\n",
         "unsupported"),
        ("fn main() { let xs = [1, 2, 3]; "
         "let mut m = xs.len().clone(); m += 1; }\n",
         "unsupported"),
        # usize through a Vec<usize> element / for binder
        ("fn main() { let xs = [1, 2, 3]; "
         "let v: Vec<usize> = vec![xs.len()]; "
         "println!(\"{}\", v[0] - 5); }\n", "unsupported"),
        ("fn main() { let xs = [1, 2, 3]; "
         "for n in 0..xs.len() { println!(\"{}\", n - 1); } "
         "}\n", "unsupported"),
        # unsorted HashMap keys: order is randomized
        ("use std::collections::HashMap;\nfn main() {\n"
         "    let mut m: HashMap<String, i64> = "
         "HashMap::new();\n"
         "    m.insert(\"b\".to_string(), 2);\n"
         "    let ks: Vec<String> = "
         "m.keys().cloned().collect();\n"
         "    println!(\"{}\", ks.join(\",\")); }\n",
         "map-order"),
        # binding a &mut Self reference would alias
        ("struct C { v: i64 }\nimpl C {\n"
         "    fn inc(&mut self) -> &mut Self { "
         "self.v += 1; self }\n}\n"
         "fn main() { let mut c = C { v: 0 }; "
         "let d = c.inc(); println!(\"{}\", d.v); }\n",
         "unsupported"),
        # unicode identifiers refuse cleanly, never crash
        ("fn main() { let café = 1; "
         "println!(\"{}\", café); }\n", "unsupported"),
        ("fn café() -> i64 { 1 }\nfn main() {}\n",
         "unsupported"),
        # constant pattern inside an enum variant
        ("const LIMIT: i64 = 5;\nenum E { A(i64), B }\n"
         "fn main() { match E::A(5) {\n"
         "    E::A(LIMIT) => println!(\"five\"),\n"
         "    _ => println!(\"other\"),\n} }\n",
         "unsupported"),
    ]
    for code, want_code in rust_bad2:
        r = tool("convert_library",
                 {"language": "rust", "code": code})
        assert not r["ok"], (code, r)
        codes = [d["code"] for d in r["diagnostics"]]
        assert want_code in codes, (want_code, r)
    print("PASS rust tier1 refusals")

    rust_cases2 = [
        # constant patterns match, they do not bind
        ("const LIMIT: i64 = 5;\nfn main() { "
         "println!(\"{}\", match 3 { LIMIT => 1, _ => 0 }); "
         "println!(\"{}\", match 5 { LIMIT => 1, _ => 0 }); }",
         "0\n1\n", 0),
        ("struct S { v: i64 }\nimpl S { const MAX: i64 = 5; "
         "fn f(&self) -> i64 { match self.v { "
         "Self::MAX => 1, _ => 0 } } }\n"
         "fn main() { let s = S { v: 5 }; "
         "println!(\"{}\", s.f()); }",
         "1\n", 0),
        # operands snapshot before a later mutation hoists
        ("struct C { v: i64 }\nimpl C { "
         "fn inc(&mut self) -> i64 { self.v += 1; self.v } }\n"
         "fn g(a: i64, b: i64) -> i64 { a * 10 + b }\n"
         "fn main() { let mut c = C { v: 1 }; "
         "println!(\"{}\", g(c.v, c.inc())); "
         "println!(\"{} {}\", c.v, c.inc()); }",
         "12\n2 3\n", 0),
        # chained &mut builder writes back to the original
        ("struct C { v: i64 }\nimpl C { "
         "fn inc(&mut self) -> &mut Self { self.v += 1; self } "
         "fn add(&mut self, n: i64) -> &mut Self { "
         "self.v += n; self } }\n"
         "fn main() { let mut c = C { v: 0 }; "
         "c.inc().add(10).inc(); println!(\"{}\", c.v); }",
         "12\n", 0),
        # brace-delimited macros keep their arguments
        ("fn main() { println!{\"hi {}\", 42} "
         "let v = vec!{1, 2, 3}; "
         "println!(\"{}\", v.len()); "
         "let s = format!{\"x{}\", 1}; println!(\"{}\", s); "
         "assert!{v.len() == 3}; }",
         "hi 42\n3\nx1\n", 0),
        # unmapped unicode case blocks trap, uncased
        # scripts pass through, final sigma sees past '
        ("fn main() { println!(\"{}\", "
         "\"ＡＢ\".to_lowercase()); }",
         "", 101),
        ("fn main() { println!(\"{}\", "
         "\"中文a\".to_uppercase()); "
         "println!(\"{}\", \"ΑΣ'Α\".to_lowercase()); }",
         "中文A\nασ'α\n", 0),
        # sorted HashMap keys are deterministic
        ("use std::collections::HashMap;\nfn main() { "
         "let mut m: HashMap<String, i64> = HashMap::new(); "
         "m.insert(\"b\".to_string(), 2); "
         "m.insert(\"a\".to_string(), 1); "
         "let mut ks: Vec<String> = "
         "m.keys().cloned().collect(); ks.sort(); "
         "println!(\"{}\", ks.join(\",\")); }",
         "a,b\n", 0),
        # huge with_capacity panics like Rust
        ("fn main() { let v: Vec<i64> = "
         "Vec::with_capacity(9223372036854775807 as usize); "
         "println!(\"{}\", v.len()); }",
         "", 101),
        ("fn main() { let s = "
         "String::with_capacity(9223372036854775807 as usize); "
         "println!(\"{}\", s.len()); }",
         "", 101),
        ("use std::collections::HashMap;\nfn main() { "
         "let m: HashMap<String, i64> = "
         "HashMap::with_capacity(9223372036854775807 as usize); "
         "println!(\"{}\", m.len()); }",
         "", 101),
        # casting usize to i64 makes arithmetic signed again
        ("fn main() { let xs = [1, 2, 3]; let n = xs.len(); "
         "let m = n as i64; println!(\"{}\", m - 5); }",
         "-2\n", 0),
    ]
    for code, want_out, want_rc in rust_cases2:
        conv = tool("convert_library",
                    {"language": "rust", "code": code})
        assert conv["ok"], (code, conv)
        ran = tool("run_ache", {"code": conv["ache_code"]})
        assert ran["rc"] == want_rc and \
            ran["stdout"] == want_out, (code, ran)
    print("PASS rust tier1 regressions")

    # C samples: convert + run against pinned expected output,
    # then differential-test against cc. cc is a hard
    # requirement of this server, so identical is asserted
    # unconditionally.
    c_expected = {
        "fib": "fib(0)=0\nfib(1)=1\nfib(2)=1\nfib(3)=2\n"
               "fib(4)=3\nfib(5)=5\nfib(6)=8\nfib(7)=13\n"
               "fib(8)=21\nfib(9)=34\nfib(10)=55\n"
               "euclid=21\n-3 -1\n",
        "arrays": "1 2 2 5 7 8 9\nsum=34 min=1 max=9\n",
        "textstats": "ache-lang len=9\nupper:ACHE-LANG\n"
                     "cmp=-1\nfind=-lang\n4 words\n",
        "shapes": "origin=(3,4) w=5 h=6 area=30\narea2=36\n"
                  "0:zero\n1:one\n2:small\n3:small\n"
                  "4:other\n-1:other\nfall=110\n",
        "floatfmt": "pi=3.14\npi=3.141593\n"
                    "sum=3.750 prod=3.125 div=3.500\n"
                    "neg=-0.13 zero=0.00 big=1.2e+04\n"
                    "width=[    3.14] left=[3.14    ]\n"
                    "g=0.1 1e+06 0.333333\n"
                    "sqrt=1.414214 floor=2 ceil=3\n"
                    "round=2.67 2 4\n",
        "loops": "total=75\nn=5 five\nnext=101\nnext=202\n"
                 "next=303\ncounter=3 hidden=16\nodds=25\n",
        "numtheory": "primes=15 sum=328\n"
                     "u=4294967295 u+1=0\nwrap=-294967296\n"
                     "bits=1039 ff 10\natoi=-42 atof=250.00\n"
                     "color=5\nfact=2432902008176640000\n",
        "wordcount": "banana 1\nfig 2\npear 3\n"
                     "3 distinct, 6 total (19)\n",
    }
    for sample, want_out in c_expected.items():
        src = open(os.path.join(HERE, "samples",
                                sample + ".c")).read()
        conv = tool("convert_library",
                    {"language": "c", "code": src,
                     "name": sample})
        assert conv["ok"], (sample, conv)
        assert conv["check"]["ok"], (sample, conv)
        ran = tool("run_ache", {"code": conv["ache_code"]})
        assert ran["rc"] == 0 and ran["stdout"] == want_out, \
            (sample, ran)
        diff = tool("differential_test",
                    {"language": "c", "code": src})
        assert diff["identical"], (sample, diff)
        print("PASS convert+run c/%s (%.1fms, %d -> %d bytes)"
              % (sample, conv["convert_ms"], conv["source_bytes"],
                 conv["ache_bytes"]))

    # C refusals: unsupported header, malloc/pointers, goto,
    # union, float, unsigned 64-bit, function-like macro,
    # array decay, double arrays, printf %p.
    c_bad = [
        ("int f(int xs[]) { xs[0] = 9; return xs[0]; }\n"
         "int main(void) { int a[1] = {1}; return f(a); }\n",
         "const-reassign", 1),
        ("#include <pthread.h>\nint main(void) { return 0; }\n",
         "unsupported-import", 1),
        ("#include <stdlib.h>\nint main(void) {\n"
         "    int *p = malloc(4);\n    return p[0];\n}\n",
         "unsupported-type", 3),
        ("int main(void) { goto end; end: return 0; }\n",
         "unsupported", 1),
        ("union U { int i; double d; };\n"
         "int main(void) { return 0; }\n", "unsupported", 1),
        ("int f(int *a) { return a[0]; }\n"
         "int main(void) { return 0; }\n",
         "unsupported-type", 1),
        ("int main(void) { float f = 1.5f; return (int)f; }\n",
         "unsupported-type", 1),
        ("unsigned long long x;\n"
         "int main(void) { return 0; }\n",
         "unsupported-type", 1),
        ("#define MAX(a, b) ((a) > (b) ? (a) : (b))\n"
         "int main(void) { return MAX(1, 2); }\n",
         "unsupported", 1),
        ("int main(void) {\n    int a[3];\n"
         "    int *p = a;\n    return p[0];\n}\n",
         "unsupported-type", 3),
        ("double xs[3];\nint main(void) { return 0; }\n",
         "unsupported-type", 1),
        ("#include <stdio.h>\nint main(void) {\n"
         "    printf(\"%p\\n\", 0);\n    return 0;\n}\n",
         "unsupported", 3),
    ]
    for code, want_code, want_line in c_bad:
        r = tool("convert_library",
                 {"language": "C", "code": code})
        assert not r["ok"], r
        assert any(d["code"] == want_code
                   and d["line"] == want_line
                   for d in r["diagnostics"]), \
            (want_code, want_line, r)
    print("PASS c refusal diagnostics")

    # C adversarial differential cases: each of these silently
    # mistranslated (or crashed the converter) before the
    # alias/hoist/double-eval/pointer-equality/high-byte/
    # unsigned-64/buffer/designator/macro/struct audit.
    c_adv = [
        ("readonly-array-param",
         "#include <stdio.h>\n"
         "int sum(int xs[], int n) { int s = 0; "
         "for (int i = 0; i < n; i++) s += xs[i]; return s; }\n"
         "int main(void) { int a[3] = {1, 2, 3}; "
         "printf(\"%d\\n\", sum(a, 3)); return 0; }\n", "6\n"),
        ("macro-redefine",
         "#include <stdio.h>\n#define X 1\n"
         "int main(void) { printf(\"%d \", X);\n"
         "#define X 2\n"
         "printf(\"%d\\n\", X); return 0; }\n", "1 2\n"),
        ("macro-nested-undef",
         "#include <stdio.h>\n#define A B\n#define B 3\n"
         "#undef B\n#define B 4\n"
         "int main(void) { printf(\"%d\\n\", A); "
         "return 0; }\n", "4\n"),
        ("high-byte-string",
         "#include <stdio.h>\n#include <string.h>\n"
         "int main(void) { const char *s = \"\\xff\" "
         "\"\\x80\" \"A\"; printf(\"%zu %d %d\\n\", "
         "strlen(s), s[0], s[1]); return 0; }\n",
         "3 -1 -128\n"),
        ("printf-c-nul",
         "#include <stdio.h>\n"
         "int main(void) { int r = printf(\"a%cb\\n\", 0); "
         "printf(\"r=%d\\n\", r); return 0; }\n",
         "a\x00b\nr=4\n"),
        ("printf-lu-negative",
         "#include <stdio.h>\n"
         "int main(void) { long x = -1; "
         "printf(\"%lu %lx\\n\", x, x); return 0; }\n",
         "18446744073709551615 ffffffffffffffff\n"),
        ("designator-size",
         "#include <stdio.h>\n"
         "int main(void) { int a[] = {[2] = 5, 6, [0] = 1}; "
         "printf(\"%zu %d %d %d %d\\n\", "
         "sizeof(a) / sizeof(a[0]), a[0], a[1], a[2], a[3]); "
         "return 0; }\n", "4 1 0 5 6\n"),
        ("switch-unsigned-case",
         "#include <stdio.h>\n"
         "int main(void) { unsigned u = 4294967295u; "
         "switch (u) { case -1: printf(\"neg\\n\"); break; "
         "default: printf(\"def\\n\"); } return 0; }\n",
         "neg\n"),
        ("printf-star-negative",
         "#include <stdio.h>\n"
         "int main(void) { printf(\"[%*d] %.*f\\n\", -5, 3, "
         "-1, 1.5); return 0; }\n", "[3    ] 1.500000\n"),
        ("enum-overflow",
         "#include <stdio.h>\n"
         "enum E { A = 2147483647, B };\n"
         "int main(void) { printf(\"%d\\n\", B); "
         "return 0; }\n", "-2147483648\n"),
        ("sizeof-struct",
         "#include <stdio.h>\n"
         "struct S { char c; int x; };\n"
         "int main(void) { printf(\"%zu\\n\", "
         "sizeof(struct S)); return 0; }\n", "8\n"),
        ("buffer-nul-and-append",
         "#include <stdio.h>\n#include <string.h>\n"
         "int main(void) { char buf[8] = \"hello\"; "
         "buf[2] = 0; printf(\"%s %zu\\n\", buf, "
         "strlen(buf)); char b2[8] = \"hi\"; b2[2] = 33; "
         "printf(\"%s\\n\", b2); return 0; }\n",
         "he 2\nhi!\n"),
        ("snprintf-zero",
         "#include <stdio.h>\n#include <string.h>\n"
         "int main(void) { char buf[8] = \"hi\"; "
         "int r = snprintf(buf, 0, \"bye\"); "
         "printf(\"%s %d\\n\", buf, r); return 0; }\n",
         "hi 3\n"),
        ("alias-after-mutate",
         "#include <stdio.h>\n#include <string.h>\n"
         "int main(void) { char buf[16] = \"hi\"; "
         "buf[0] = 88; char *p = buf; printf(\"%s\\n\", p); "
         "return 0; }\n", "Xi\n"),
        ("loop-cond-pure-helpers",
         "#include <stdio.h>\n#include <string.h>\n"
         "#include <ctype.h>\n#include <stdlib.h>\n"
         "int main(void) { const char *s = \"123a\"; "
         "int i = 0; while (isdigit(s[i])) i++; "
         "int x = -3; int c = 0; "
         "while (abs(x) > 0) { c++; x++; } "
         "printf(\"%d %d\\n\", i, c); return 0; }\n",
         "3 3\n"),
        ("double-eval-strchr-plus",
         "#include <stdio.h>\n#include <string.h>\n"
         "int calls = 0;\n"
         "const char *get(void) { calls++; return \"hello\"; }\n"
         "int main(void) { const char *p = strchr(get(), 101); "
         "const char *q = get() + 1; "
         "printf(\"%s %s %d\\n\", p, q, calls); "
         "return 0; }\n", "ello ello 2\n"),
        ("name-collisions",
         "#include <stdio.h>\n"
         "struct S { int len; int len_v; };\n"
         "int main(void) { int len = 1; int len_v = 2; "
         "len = 10; struct S s; s.len = 3; s.len_v = 4; "
         "printf(\"%d %d %d %d\\n\", len, len_v, s.len, "
         "s.len_v); return 0; }\n", "10 2 3 4\n"),
        ("forward-struct",
         "#include <stdio.h>\n"
         "struct S; struct S { int x; };\n"
         "int main(void) { struct S s; s.x = 7; "
         "printf(\"%d\\n\", s.x); return 0; }\n", "7\n"),
        ("field-buffer-write",
         "#include <stdio.h>\n#include <string.h>\n"
         "struct S { char buf[16]; };\n"
         "int main(void) { struct S s; strcpy(s.buf, \"hi\"); "
         "s.buf[0] = 88; printf(\"%s\\n\", s.buf); "
         "return 0; }\n", "Xi\n"),
        ("toupper-eof",
         "#include <stdio.h>\n#include <ctype.h>\n"
         "int main(void) { printf(\"%d %d\\n\", toupper(-1), "
         "tolower(-1)); return 0; }\n", "-1 -1\n"),
        ("bare-block-shadow",
         "#include <stdio.h>\n"
         "int main(void) { int x = 1; { int x = 2; "
         "printf(\"%d\", x); } printf(\"%d\\n\", x); "
         "return 0; }\n", "21\n"),
        ("for-shadow",
         "#include <stdio.h>\n"
         "int main(void) { int i = 7; "
         "for (int i = 0; i < 2; i++) { int i = 9; "
         "printf(\"%d\", i); } printf(\"%d\\n\", i); "
         "return 0; }\n", "997\n"),
        ("shadow-type-change",
         "#include <stdio.h>\n"
         "int main(void) { int x = 1; { double x = 2.5; "
         "printf(\"%f \", x); } { const char *x = \"s\"; "
         "printf(\"%s \", x); } printf(\"%d\\n\", x); "
         "return 0; }\n", "2.500000 s 1\n"),
        ("shadow-param-global",
         "#include <stdio.h>\nint x = 5;\n"
         "int f(int x) { { int x = 9; printf(\"%d \", x); } "
         "return x; }\n"
         "int main(void) { printf(\"%d %d\\n\", f(3), x); "
         "return 0; }\n", "9 3 5\n"),
        ("neg-zero",
         "#include <stdio.h>\n"
         "int main(void) { double z = 0.0; "
         "printf(\"%f %f\\n\", -z, -0.0); return 0; }\n",
         "-0.000000 -0.000000\n"),
        ("abs-int-min",
         "#include <stdio.h>\n#include <stdlib.h>\n"
         "#include <limits.h>\n"
         "int main(void) { printf(\"%d %d\\n\", "
         "abs(INT_MIN), abs(-5)); return 0; }\n",
         "-2147483648 5\n"),
        ("struct-param-mutate",
         "#include <stdio.h>\n#include <string.h>\n"
         "struct P { int x; char buf[16]; };\n"
         "void f(struct P p) { p.x = 9; p.x++; "
         "p.buf[0] = 88; printf(\"%d %s\\n\", p.x, p.buf); }\n"
         "int main(void) { struct P p; p.x = 1; "
         "strcpy(p.buf, \"hi\"); f(p); "
         "printf(\"%d %s\\n\", p.x, p.buf); return 0; }\n",
         "10 Xi\n1 hi\n"),
        ("buffer-past-nul-read",
         "#include <stdio.h>\n"
         "int main(void) { char buf[16] = \"hi\"; "
         "printf(\"%d %d %d\\n\", buf[2], buf[10], buf[15]); "
         "buf[10] = 0; printf(\"%d %s\\n\", buf[10], buf); "
         "return 0; }\n", "0 0 0\n0 hi\n"),
        ("buffer-append-then-past-nul",
         "#include <stdio.h>\n"
         "int main(void) { char buf[6] = \"hi\"; "
         "buf[2] = 33; printf(\"%s %d\\n\", buf, buf[5]); "
         "return 0; }\n", "hi! 0\n"),
        ("switch-shadow",
         "#include <stdio.h>\n"
         "int main(void) { int x = 1; switch (2) { "
         "case 1: printf(\"a\"); break; "
         "case 2: ; int x = 2; printf(\"%d\", x); break; } "
         "printf(\"%d\\n\", x); return 0; }\n", "21\n"),
        # double -> long above 2^53 must be exact (decimal
        # digit extraction rounded); INT64_MIN converts,
        # narrow/unsigned truncation edges keep C meaning
        ("double-to-long-exact",
         "#include <stdio.h>\n"
         "long take(long v) { return v; }\n"
         "long give(double x) { return x; }\n"
         "int main(void) {\n"
         "  double x = 1234567890123456789.0;\n"
         "  long a; a = x;\n"
         "  printf(\"%ld %ld %ld\\n\", a, give(x), take(x));\n"
         "  printf(\"%ld %d %u %d\\n\", (long)-x, "
         "(int)2147483647.9, (unsigned)4294967295.9, "
         "(signed char)-128.9);\n"
         "  double m = -9223372036854775808.0;\n"
         "  printf(\"%ld %ld\\n\", (long)m, "
         "(long)(m + 2048.0));\n"
         "  printf(\"%d %d\\n\", (unsigned char)255.9, "
         "(unsigned)-0.5);\n"
         "  return 0; }\n",
         "1234567890123456768 1234567890123456768 "
         "1234567890123456768\n"
         "-1234567890123456768 2147483647 4294967295 -128\n"
         "-9223372036854775808 -9223372036854773760\n"
         "255 0\n"),
    ]
    for name, src, want_out in c_adv:
        conv = tool("convert_library",
                    {"language": "c", "code": src, "name": name})
        assert conv["ok"], (name, conv)
        assert conv["check"]["ok"], (name, conv)
        ran = tool("run_ache", {"code": conv["ache_code"]})
        assert ran["rc"] == 0 and ran["stdout"] == want_out, \
            (name, ran)
        diff = tool("differential_test",
                    {"language": "c", "code": src})
        assert diff["identical"], (name, diff)
    print("PASS c adversarial differential")

    # Out-of-range double -> int is UB in C; the converted
    # code traps named instead of saturating or wrapping.
    for src in (
            "int main(void) { double x = "
            "9223372036854775808.0; long v = (long)x; "
            "return (int)v; }\n",
            "int main(void) { double x = 0.0 / 0.0; "
            "long v = (long)x; return (int)v; }\n",
            "int main(void) { double x = 4294967296.0; "
            "unsigned v = (unsigned)x; return (int)v; }\n",
            "int main(void) { double x = -129.0; "
            "signed char v = (signed char)x; return v; }\n"):
        conv = tool("convert_library",
                    {"language": "c", "code": src})
        assert conv["ok"], conv
        ran = tool("run_ache", {"code": conv["ache_code"]})
        assert ran["rc"] == 1 and \
            "float to int conversion out of range" in \
            ran["stderr"], ran
    print("PASS c float-to-int range traps")

    # C adversarial refusals: alias staleness, hoist escapes,
    # pointer equality, smuggled unsigned-64/long-double,
    # trailing buffer bytes, struct shadowing, and friends
    # must refuse with a diagnostic, never emit wrong code.
    c_adv_bad = [
        ("#include <stdio.h>\n#include <string.h>\n"
         "int main(void) {\n"
         "    char buf[16] = \"hi\";\n"
         "    char *p = buf;\n"
         "    buf[0] = 88;\n"
         "    printf(\"%s\\n\", p); return 0; }\n",
         "alias-stale", 5),
        ("#include <stdio.h>\n"
         "int main(void) { int i = 0; "
         "while (putchar(65 + i) < 100) i++; return 0; }\n",
         "unsupported", 2),
        ("#include <stdio.h>\n"
         "int main(void) { int x = 0; int y = 0; "
         "int r = x && (1 + (y = 5)); "
         "printf(\"%d %d\\n\", r, y); return 0; }\n",
         "unsupported", 2),
        ("#include <stdio.h>\n"
         "int main(void) { int r = 0 ? putchar(65) : 66; "
         "printf(\"%d\\n\", r); return 0; }\n",
         "unsupported", 2),
        ("#include <stdio.h>\n#include <string.h>\n"
         "int main(void) { char a[4] = \"hi\"; "
         "char b[4] = \"hi\"; printf(\"%d\\n\", a == b); "
         "return 0; }\n", "unsupported", 3),
        ("#include <stdio.h>\n"
         "int main(void) { unsigned char buf[4] = {200, 0}; "
         "printf(\"%d\\n\", buf[0]); return 0; }\n",
         "unsupported-type", 2),
        ("#include <stdio.h>\n#include <string.h>\n"
         "int main(void) { size_t n = 0; n = n - 1; "
         "printf(\"%d\\n\", n > 0); return 0; }\n",
         "unsupported-type", 3),
        ("#include <stdio.h>\n"
         "int main(void) { printf(\"%d\\n\", 0ul - 1 > 0); "
         "return 0; }\n", "unsupported-type", 2),
        ("#include <stdio.h>\n"
         "int main(void) { long double x = 1.5L; "
         "printf(\"%f\\n\", (double)x); return 0; }\n",
         "unsupported-type", 2),
        ("#include <stdio.h>\n"
         "int main(void) { char buf[8] = "
         "{'h', 'i', 0, 'x'}; printf(\"%s\\n\", buf); "
         "return 0; }\n", "unsupported", 2),
        ("#include <stdio.h>\n"
         "int f(void) { static int x = 1 ? 10 : 20; "
         "return x; }\n"
         "int main(void) { printf(\"%d\\n\", f()); "
         "return 0; }\n", "unsupported", 2),
        ("#include <stdio.h>\n"
         "struct S { int x; };\n"
         "int main(void) { struct S s = {1, 2}; "
         "printf(\"%d\\n\", s.x); return 0; }\n",
         "unsupported", 3),
        ("#include <stdio.h>\n"
         "struct S { int x; };\n"
         "int main(void) { { struct S { double y; }; "
         "struct S b; b.y = 2.5; printf(\"%f\\n\", b.y); } "
         "return 0; }\n", "syntax", 3),
        ("#include <stdio.h>\n"
         "int f(int x);\n"
         "int main(void) { printf(\"%d\\n\", f(1)); "
         "return 0; }\n", "unknown-call", 3),
        ("#include <stdio.h>\n"
         "int f(void) { }\n"
         "int main(void) { printf(\"%d\\n\", f()); "
         "return 0; }\n", "unsupported", 2),
        ("#include <stdio.h>\n"
         "int main(void) { printf(\"%s\\n\", NULL); "
         "return 0; }\n", "unsupported", 2),
        ("#include <stdio.h>\n#include <string.h>\n"
         "int main(void) { char buf[8]; "
         "sprintf(buf, \"a%cb\", 0); printf(\"%s\\n\", buf); "
         "return 0; }\n", "unsupported", 3),
        ("#include <stdio.h>\n"
         "int main(void) { printf(\"%d\\n\", X); "
         "return 0; }\n#define X 3\n", "unknown-name", 2),
        ("#include <stdio.h>\n"
         "int main(void) { char buf[6] = \"hi\"; "
         "buf[3] = 'x'; printf(\"%s\\n\", buf); "
         "return 0; }\n", "unsupported", 2),
        ("".join("#define A%d %s\n" % (
            i, "1" if i == 0 else "A%d A%d" % (i - 1, i - 1))
            for i in range(24))
         + "int main(void) { return A23; }\n",
         "unsupported", 25),
    ]
    for code, want_code, want_line in c_adv_bad:
        r = tool("convert_library",
                 {"language": "c", "code": code})
        assert not r["ok"], r
        assert any(d["code"] == want_code
                   and d["line"] == want_line
                   for d in r["diagnostics"]), \
            (want_code, want_line, r)
    print("PASS c adversarial refusal diagnostics")

    # refusal is a clean diagnostic, not wrong code
    bad = tool("convert_library", {"language": "python", "code":
               "import os\n\ndef f(x):\n    return x + 1\n"})
    assert not bad["ok"] and bad["diagnostics"], bad
    assert bad["diagnostics"][0]["line"] == 1, bad
    amb = tool("convert_library", {"language": "python", "code":
               "def double(x):\n    return x * 2\n"})
    assert not amb["ok"], amb
    assert amb["diagnostics"][0]["code"] == "ambiguous-type", amb
    print("PASS refusal diagnostics")

    # Python silent-mistranslation regressions: each snippet is
    # differential-tested against CPython, so a conversion that
    # drops an optional argument, snapshots a live list, sorts
    # dict keys, or traps on a negative index fails here.
    py_regressions = [
        # read-only list[int]/list[str] parameters
        "def total(xs: list[int]) -> int:\n"
        "    s = 0\n"
        "    for x in xs:\n"
        "        s += x\n"
        "    return s + len(xs)\n"
        "def nwords(xs: list[str]) -> int:\n"
        "    return len(xs)\n"
        "if __name__ == \"__main__\":\n"
        "    print(total([1, 2, 3]))\n"
        "    print(total([]))\n"
        "    print(nwords([\"a\", \"b\"]))\n",
        # optional method arguments + empty split/replace
        "if __name__ == \"__main__\":\n"
        "    print(\"xxhixx\".strip(\"x\"))\n"
        "    print(\"a,b,c\".split(\",\", 1)[1])\n"
        "    print(len(\"\".split(\",\")))\n"
        "    print(len(\"\".split()))\n"
        "    print(\"aaa\".replace(\"a\", \"b\", 2))\n"
        "    print(\"abc\".replace(\"\", \"-\"))\n"
        "    print(\"hello\".find(\"l\", 3))\n"
        "    print(\"hello\".count(\"l\", 0, 3))\n"
        "    print(\"hello\".startswith(\"ell\", 1))\n",
        # and/or as values, conditional expression, f-string !s
        "if __name__ == \"__main__\":\n"
        "    name = \"\"\n"
        "    print(name or \"anon\")\n"
        "    print(5 and 7)\n"
        "    print(\"big\" if 5 > 3 else \"small\")\n"
        "    print(f\"{42!s}\")\n",
        # live list iteration + dict insertion order
        "if __name__ == \"__main__\":\n"
        "    xs = [1, 2, 3]\n"
        "    for v in xs:\n"
        "        print(v)\n"
        "        if v == 1:\n"
        "            xs.append(99)\n"
        "    d = {}\n"
        "    d[\"banana\"] = 1\n"
        "    d[\"apple\"] = 2\n"
        "    d[\"banana\"] = 10\n"
        "    for k in d.keys():\n"
        "        print(k)\n"
        "        print(d[k])\n",
        # codepoint ord/chr/len/index + int(float)
        "if __name__ == \"__main__\":\n"
        "    print(ord(\"\u00e9\"))\n"
        "    print(chr(233))\n"
        "    print(len(\"h\u00e9llo\"))\n"
        "    print(\"h\u00e9llo\"[-1])\n"
        "    print(int(2.9))\n"
        "    print(int(-2.9))\n",
        # stepped/negative range, continue, loop-var assignment,
        # negative index and slice bounds
        "if __name__ == \"__main__\":\n"
        "    for i in range(10, 0, -3):\n"
        "        print(i)\n"
        "    for i in range(0, 10, 3):\n"
        "        if i == 3:\n"
        "            continue\n"
        "        print(i)\n"
        "    xs = [10, 20, 30]\n"
        "    print(xs[-1])\n"
        "    xs[-1] = 99\n"
        "    print(xs[2])\n"
        "    print(\"hello\"[-2:])\n"
        "    print(\"hello\"[:-1])\n",
        # ASCII upper/lower on a variable receiver
        "def shout(s: str) -> str:\n"
        "    return s.upper()\n"
        "if __name__ == \"__main__\":\n"
        "    print(shout(\"hello\"))\n"
        "    print(\"HELLO\".lower())\n",
        # dict.get default is evaluated eagerly, before the
        # lookup, even when the key exists (and may fill it)
        "d = {}\n"
        "def fill() -> int:\n"
        "    print(\"fill\")\n"
        "    d[\"a\"] = 7\n"
        "    return 9\n"
        "def key() -> str:\n"
        "    print(\"key\")\n"
        "    return \"a\"\n"
        "if __name__ == \"__main__\":\n"
        "    print(d.get(key(), fill()))\n"
        "    print(d.get(\"a\", fill()))\n"
        "    print(d.get(\"missing\", 3))\n",
        # signed zero survives unary minus and printing;
        # float min/max keep the first argument against NaN
        # (and signed zero), evaluating each argument once
        "def one() -> float:\n"
        "    print(\"one\")\n"
        "    return 1.0\n"
        "if __name__ == \"__main__\":\n"
        "    x = 0.0\n"
        "    print(-x)\n"
        "    print(str(-x))\n"
        "    print(min(1.0, float(\"nan\")))\n"
        "    print(min(float(\"nan\"), 1.0))\n"
        "    print(max(1.0, float(\"nan\")))\n"
        "    print(max(float(\"nan\"), 1.0))\n"
        "    print(min(-x, x))\n"
        "    print(min(x, -x))\n"
        "    print(max(-x, x))\n"
        "    print(min(one(), 2.0))\n",
        # \x1c-\x1f are Python whitespace for split/strip
        "if __name__ == \"__main__\":\n"
        "    print(len(\"a\\x1cb\\x1dc\\x1ed\\x1fe\".split()))\n"
        "    print(len(\"a\\x1cb\".rsplit()))\n"
        "    print(len((\"\\x1c\\x1dx\\x1e\\x1f\").strip()))\n"
        "    print(len((\"\\x1cx\\x1f\").lstrip()))\n"
        "    print(len((\"\\x1cx\\x1f\").rstrip()))\n",
        # side effects evaluated once, in Python order
        "def idx() -> int:\n"
        "    print(\"idx\")\n"
        "    return 1\n"
        "def val() -> int:\n"
        "    print(\"val\")\n"
        "    return 9\n"
        "if __name__ == \"__main__\":\n"
        "    xs = [10, 20, 30]\n"
        "    xs[idx()] += 5\n"
        "    print(xs[1])\n"
        "    xs[idx()] = val()\n"
        "    print(xs[1])\n",
        # method body forward-referencing a later function is
        # fine when the call itself happens after both exist;
        # an annotation naming a builtin the module later
        # shadows still evaluated the builtin at def time
        "class C:\n"
        "    def __init__(self, v: int):\n"
        "        self.v = v\n"
        "    def m(self) -> int:\n"
        "        return g() + self.v\n"
        "def g() -> int:\n"
        "    return 5\n"
        "def f(v: int) -> int:\n"
        "    return v\n"
        "int = 5\n"
        "if __name__ == \"__main__\":\n"
        "    c = C(1)\n"
        "    print(c.m())\n"
        "    print(f(2))\n",
        # __init__ returning None and a string self annotation
        # evaluate harmlessly and must keep converting
        "class C:\n"
        "    def __init__(self, v: int) -> None:\n"
        "        self.v = v\n"
        "    def m(self: \"C\") -> int:\n"
        "        return self.v\n"
        "if __name__ == \"__main__\":\n"
        "    print(C(3).m())\n",
        # string annotations are not evaluated, function-local
        # annotations are not evaluated, and generic aliases
        # of builtin types evaluate harmlessly: all convert
        "x: \"Missing\" = 1\n"
        "xs: list[int] = [1, 2]\n"
        "def f() -> int:\n"
        "    y: Missing = 2\n"
        "    return y\n"
        "if __name__ == \"__main__\":\n"
        "    z: \"Missing\" = 3\n"
        "    print(x + xs[1] + f() + z)\n",
        # repeated __all__ assignments are dropped, so they
        # may repeat without emitting a second definition
        "__all__ = [\"a\"]\n"
        "__all__ = [\"b\"]\n"
        "if __name__ == \"__main__\":\n"
        "    print(1)\n",
    ]
    for src in py_regressions:
        diff = tool("differential_test",
                    {"language": "python", "code": src})
        assert diff["identical"], diff
    print("PASS python silent-mistranslation regressions")

    # Python refusals for the classes with no exact bridge:
    # never emit silently-wrong code for these.
    py_bad = [
        ("def f(xs: list[int]) -> int:\n"
         "    xs.append(1)\n"
         "    return len(xs)\n", "list-mutation"),
        ("def f(xs: list[int]) -> int:\n"
         "    ys = xs\n"
         "    ys.append(1)\n"
         "    return 0\n", "list-mutation"),
        ("if __name__ == \"__main__\":\n"
         "    x = \"hi\"\n"
         "    print(f\"{x!r}\")\n", "unsupported"),
        ("class P:\n"
         "    def __init__(self, x: int):\n"
         "        self.x = x\n"
         "if __name__ == \"__main__\":\n"
         "    p = P(1)\n"
         "    q = p\n"
         "    q.x = 9\n", "struct-alias"),
        ("class P:\n"
         "    def __init__(self, x: int):\n"
         "        self.x = x\n"
         "    def inc(self) -> int:\n"
         "        self.x = self.x + 1\n"
         "        return self.x\n", "struct-mutation"),
        ("if __name__ == \"__main__\":\n"
         "    d = {\"a\": 1}\n"
         "    for k in d.keys():\n"
         "        d[\"b\"] = 2\n", "mutate-during-iteration"),
        ("def f() -> int:\n"
         "    print(\"f\")\n"
         "    return 5\n"
         "if __name__ == \"__main__\":\n"
         "    print(1 < f() < 10)\n", "side-effect"),
        ("if __name__ == \"__main__\":\n"
         "    d = {\"a\": 1}\n"
         "    print(d.get(\"b\"))\n", "unsupported"),
        ("if __name__ == \"__main__\":\n"
         "    print(len(\"hi\", \"extra\"))\n", "arity"),
        # Unicode case mapping has no ASCII-only bridge:
        # 'é'.upper() is 'É' and 'ß'.upper() is 'SS' in Python
        ("if __name__ == \"__main__\":\n"
         "    print(\"\\u00e9\".upper())\n", "unsupported"),
        ("if __name__ == \"__main__\":\n"
         "    print(\"\\u00df\".upper())\n", "unsupported"),
        ("if __name__ == \"__main__\":\n"
         "    print(\"\\u0130\".lower())\n", "unsupported"),
        # lone surrogates cannot be represented (and would
        # make the generated code unencodable as UTF-8)
        ("s = \"\\ud800\"\n", "unsupported"),
        ("if __name__ == \"__main__\":\n"
         "    x = 1\n"
         "    print(f\"\\ud800{x}\")\n", "unsupported"),
        ("if __name__ == \"__main__\":\n"
         "    print(chr(55296))\n", "unsupported"),
        ("if __name__ == \"__main__\":\n"
         "    print(\"hi\".split(\"\"))\n", "empty-separator"),
        ("if __name__ == \"__main__\":\n"
         "    x = 1\n"
         "    x = \"hi\"\n", "type-change"),
        # module order: Python binds names top to bottom and
        # the main guard runs where it stands; Ache hoists, so
        # a use before its definition must refuse, not convert
        # a NameError into a working program
        ("x = y + 1\n"
         "y = 2\n", "unsupported-order"),
        ("x = f()\n"
         "def f() -> int:\n"
         "    return 3\n", "unsupported-order"),
        ("def f() -> int:\n"
         "    return x\n"
         "y = f()\n"
         "x = 5\n", "unsupported-order"),
        ("if __name__ == \"__main__\":\n"
         "    print(f())\n"
         "def f() -> int:\n"
         "    return 3\n", "unsupported-order"),
        # method calls run the method body immediately too:
        # its references must already be defined, whether the
        # call is at module level or inside a called function
        ("class C:\n"
         "    def __init__(self, v: int):\n"
         "        self.v = v\n"
         "    def m(self) -> int:\n"
         "        return g()\n"
         "c = C(1)\n"
         "y = c.m()\n"
         "def g() -> int:\n"
         "    return 5\n", "unsupported-order"),
        ("class C:\n"
         "    def __init__(self, v: int):\n"
         "        self.v = v\n"
         "    def m(self) -> int:\n"
         "        return g()\n"
         "def f() -> int:\n"
         "    c = C(1)\n"
         "    return c.m()\n"
         "y = f()\n"
         "def g() -> int:\n"
         "    return 5\n", "unsupported-order"),
        ("class C:\n"
         "    def __init__(self, v: int):\n"
         "        self.v = v\n"
         "    def m(self) -> int:\n"
         "        return self.n()\n"
         "    def n(self) -> int:\n"
         "        return x\n"
         "y = C(1).m()\n"
         "x = 5\n", "unsupported-order"),
        # the __init__ signature is evaluated at class
        # definition but discarded by the struct conversion:
        # defaults, decorators, exotic parameters, and
        # annotations must not be silently dropped
        ("class C:\n"
         "    def __init__(self, v: int = missing):\n"
         "        self.v = v\n", "unsupported"),
        ("def s() -> int:\n"
         "    print(\"s\")\n"
         "    return 1\n"
         "class C:\n"
         "    def __init__(self, v: int = s()):\n"
         "        self.v = v\n", "unsupported"),
        ("class C:\n"
         "    @missing\n"
         "    def __init__(self, v: int):\n"
         "        self.v = v\n", "unsupported"),
        ("class C:\n"
         "    def __init__(self, v: int) -> Missing:\n"
         "        self.v = v\n", "unsupported-type"),
        ("class C:\n"
         "    def __init__(self, v: int, w: Missing):\n"
         "        self.v = v\n", "unsupported-type"),
        ("class C:\n"
         "    def __init__(self, v: int, *, w: int = missing):\n"
         "        self.v = v\n", "unsupported"),
        ("class C:\n"
         "    def __init__(self, v: int, *rest: Missing):\n"
         "        self.v = v\n", "unsupported"),
        ("class C:\n"
         "    def __init__(self: Missing, v: int):\n"
         "        self.v = v\n", "unsupported-type"),
        ("class C:\n"
         "    def __init__(self, v: int):\n"
         "        self.v = v\n"
         "    def m(self: Missing) -> int:\n"
         "        return self.v\n", "unsupported-type"),
        # parameters that do not fill the fields one-to-one
        # in order would change the constructor's arity or
        # argument order
        ("class C:\n"
         "    def __init__(self, v: int, w: int):\n"
         "        self.v = v\n", "unsupported"),
        ("class C:\n"
         "    def __init__(self, h: int, w: int):\n"
         "        self.w = w\n"
         "        self.h = h\n", "unsupported"),
        ("class C:\n"
         "    def __init__(self):\n"
         "        self.v = 1\n", "unsupported"),
        # module-level and main-guard annotations are
        # evaluated in Python; dropping one must not drop a
        # NameError or a side effect
        ("x: Missing = 1\n", "unsupported-type"),
        ("def s() -> int:\n"
         "    print(\"s\")\n"
         "    return 1\n"
         "x: s() = 1\n", "unsupported-type"),
        ("xs: list[Missing] = [1, 2]\n", "unsupported-type"),
        ("if __name__ == \"__main__\":\n"
         "    x: Missing = 1\n"
         "    print(x)\n", "unsupported-type"),
        ("if __name__ == \"__main__\":\n"
         "    xs: list[Missing] = [1]\n"
         "    print(xs[0])\n", "unsupported-type"),
        # top-level redefinition/reassignment converts to a
        # duplicate definition or a bare assignment Ache
        # rejects, so it must refuse instead of saying ok
        ("x = 1\n"
         "x = 2\n", "unsupported"),
        ("x: int = 1\n"
         "x = 2\n", "unsupported"),
        ("def f() -> int:\n"
         "    return 1\n"
         "def f() -> int:\n"
         "    return 2\n", "unsupported"),
        ("class C:\n"
         "    def __init__(self, v: int):\n"
         "        self.v = v\n"
         "class C:\n"
         "    def __init__(self, v: int):\n"
         "        self.v = v\n", "unsupported"),
        ("def f() -> int:\n"
         "    return 1\n"
         "f = 2\n", "unsupported"),
        ("class C:\n"
         "    def __init__(self, v: int):\n"
         "        self.v = v\n"
         "C = 2\n", "unsupported"),
        ("f = 2\n"
         "def f() -> int:\n"
         "    return 1\n", "unsupported"),
        ("class C:\n"
         "    def __init__(self, v: int):\n"
         "        self.v = v\n"
         "    def m(self) -> int:\n"
         "        return 1\n"
         "    def m(self) -> int:\n"
         "        return 2\n", "unsupported"),
        ("if __name__ == \"__main__\":\n"
         "    print(1)\n"
         "if __name__ == \"__main__\":\n"
         "    print(2)\n", "unsupported"),
        # a plain user class is not subscriptable, so this
        # evaluated annotation raises TypeError in Python
        ("class C:\n"
         "    def __init__(self, v: int):\n"
         "        self.v = v\n"
         "x: C[int] = 1\n", "unsupported-type"),
        # a user class shadowing a builtin generic alias is
        # not subscriptable either
        ("class list:\n"
         "    def __init__(self, v: int):\n"
         "        self.v = v\n"
         "x: list[int] = 1\n", "unsupported-type"),
        # a tuple is not a union operand
        ("class C:\n"
         "    def __init__(self, v: int):\n"
         "        self.v = v\n"
         "    def m(self: (int, str) | float) -> int:\n"
         "        return self.v\n", "unsupported-type"),
        # a name bound only in a dead branch is not bound for
        # a later evaluated guard annotation
        ("if __name__ == \"__main__\":\n"
         "    if False:\n"
         "        y = 1\n"
         "    x: y = 2\n"
         "    print(x)\n", "unsupported-type"),
        # two methods generating one Ache function name
        ("class A_B:\n"
         "    def __init__(self, v: int):\n"
         "        self.v = v\n"
         "    def c(self) -> int:\n"
         "        return self.v\n"
         "class A:\n"
         "    def __init__(self, v: int):\n"
         "        self.v = v\n"
         "    def B_c(self) -> int:\n"
         "        return self.v + 1\n", "unsupported"),
        # dropped __all__ must not drop a call or a read
        ("def s() -> int:\n"
         "    print(\"s\")\n"
         "    return 1\n"
         "__all__ = s()\n", "unsupported"),
        ("__all__ = [\"a\"]\n"
         "if __name__ == \"__main__\":\n"
         "    print(__all__[0])\n", "unsupported"),
        # receiver narrowing trusts the value, not a lying
        # annotation: c holds a D, whose m runs g early
        ("class C:\n"
         "    def __init__(self, v: int):\n"
         "        self.v = v\n"
         "    def m(self) -> int:\n"
         "        return self.v\n"
         "class D:\n"
         "    def __init__(self, v: int):\n"
         "        self.v = v\n"
         "    def m(self) -> int:\n"
         "        return g()\n"
         "c: C = D(1)\n"
         "y = c.m()\n"
         "def g() -> int:\n"
         "    return 5\n", "unsupported-order"),
    ]
    for code, want_code in py_bad:
        r = tool("convert_library",
                 {"language": "python", "code": code})
        assert not r["ok"], r
        codes = [d["code"] for d in r["diagnostics"]]
        assert want_code in codes, (want_code, r)
    print("PASS python refusal diagnostics")

    # A variable receiver cannot be proven ASCII, so upper()
    # must trap on non-ASCII input instead of silently leaving
    # it unchanged the way the ASCII-only builtin would.
    conv = tool("convert_library", {"language": "python", "code":
                "if __name__ == \"__main__\":\n"
                "    s = \"caf\\u00e9\"\n"
                "    print(s.upper())\n"})
    assert conv["ok"], conv
    ran = tool("run_ache", {"code": conv["ache_code"]})
    assert ran["rc"] != 0 and "non-ASCII" in ran["stderr"], ran
    print("PASS python non-ASCII upper traps")

    # chr(0)/chr(surrogate) through a variable trap with a
    # message saying the result cannot be represented, not
    # that the argument is out of range; int()/float() of
    # Unicode decimal digits trap saying only ASCII digits
    # are converted (Python accepts them).
    for code, want in [
            ("if __name__ == \"__main__\":\n"
             "    n = 0\n"
             "    print(chr(n))\n", "chr(0) cannot be represented"),
            ("if __name__ == \"__main__\":\n"
             "    n = 55296\n"
             "    print(chr(n))\n", "surrogate codepoint"),
            ("if __name__ == \"__main__\":\n"
             "    n = 1114112\n"
             "    print(chr(n))\n", "arg not in range(0x110000)"),
            ("if __name__ == \"__main__\":\n"
             "    print(int(\"\\u0663\"))\n",
             "only ASCII digits are converted"),
            ("if __name__ == \"__main__\":\n"
             "    print(float(\"\\u0663.5\"))\n",
             "only ASCII digits are converted"),
            # \x1c-\x1f are split/strip whitespace in Python
            # but not numeric-parse whitespace
            ("if __name__ == \"__main__\":\n"
             "    print(int(\"\\x1c3\"))\n",
             "only ASCII digits are converted"),
            ("if __name__ == \"__main__\":\n"
             "    print(float(\"\\x1f3.5\"))\n",
             "only ASCII digits are converted"),
            ("if __name__ == \"__main__\":\n"
             "    print(int(\"\\x1c10\", 16))\n",
             "only ASCII digits are converted")]:
        conv = tool("convert_library",
                    {"language": "python", "code": code})
        assert conv["ok"], conv
        ran = tool("run_ache", {"code": conv["ache_code"]})
        assert ran["rc"] != 0 and want in ran["stderr"], (want, ran)
    print("PASS python chr/int/float trap messages")
    # P0 trust: launcher failure / truncation / invalid UTF-8
    # is inconclusive, never identical; a launched nonzero exit
    # compares normally.
    sys.path.insert(0, HERE)
    import server as mcp_server
    conv = {"ache_code": "x", "convert_ms": 0}
    base = {"rc": 1, "stdout": "", "stderr": ""}
    for bad in ({"launch_failed": True},
                {"output_truncated": True},
                {"stdout_invalid_utf8": True},
                {"sandbox_unavailable": True},
                {"timed_out": True}):
        r = mcp_server.diff_verdict(dict(base, **bad),
                                    dict(base, **bad), conv)
        assert not r["identical"], (bad, r)
        assert r["diagnostics"][0]["code"] == "inconclusive", r
    r = mcp_server.diff_verdict(dict(base), dict(base), conv)
    assert r["identical"], r
    print("PASS diff verdict inconclusive")

    # The sandboxed cwd is read-only at /work with a capped
    # tmpfs scratch dir as the working directory, so a run
    # cannot fill the host disk file by file (RLIMIT_FSIZE
    # only caps each file). Only the Go compile step,
    # which hands its output binary back through the cwd,
    # keeps a writable bind.
    mounts, chdir, home = mcp_server._work_mounts(
        "/tmp/x", ".ache-launch-1", False)
    assert mounts[:2] == ["--ro-bind", "/tmp/x"], mounts
    assert "/work/.scratch" in mounts, mounts
    assert str(64 << 20) in mounts, mounts
    assert chdir == home == "/work/.scratch", (chdir, home)
    mounts, chdir, home = mcp_server._work_mounts(
        "/tmp/x", ".ache-launch-1", True)
    assert mounts == ["--bind", "/tmp/x", "/work"], mounts
    assert chdir == home == "/work", (chdir, home)
    import tempfile
    with tempfile.TemporaryDirectory() as d:
        escape = "escape-" + os.path.basename(d)
        script = os.path.join(d, "w.py")
        with open(script, "w") as f:
            f.write(
                "open('rel.txt', 'w').write('x')\n"
                "print('rel-ok')\n"
                "try:\n"
                "    open('../%s', 'w').write('x')\n"
                "    print('escape-ok')\n"
                "except OSError:\n"
                "    print('escape-blocked')\n"
                "try:\n"
                "    for i in range(80):\n"
                "        with open('f%%d' %% i, 'wb') as g:\n"
                "            g.write(b'x' * (1 << 20))\n"
                "    print('many-ok')\n"
                "except OSError:\n"
                "    print('many-blocked')\n" % escape)
        r = mcp_server.run_limited(
            [sys.executable, script], timeout=30, cwd=d,
            isolate=True)
        if not r.get("sandbox_unavailable") \
                and not r.get("launch_failed"):
            assert r["rc"] == 0, r
            assert "rel-ok" in r["stdout"], r
            assert "escape-blocked" in r["stdout"], r
            assert "many-blocked" in r["stdout"], r
            assert not os.path.exists(
                os.path.join(os.path.dirname(d), escape))
    print("PASS sandbox work cap")

    # Python arbitrary precision: provable overflow refused,
    # runtime overflow traps instead of wrapping.
    r = tool("convert_library", {"language": "python", "code":
             "if __name__ == \"__main__\":\n"
             "    print(9223372036854775807 + 1)\n"})
    assert not r["ok"], r
    assert r["diagnostics"][0]["code"] == "int-range", r
    r = tool("differential_test", {"language": "python", "code":
             "if __name__ == \"__main__\":\n"
             "    x = 9223372036854775807\n"
             "    print(x + 1)\n"})
    assert not r["identical"], r
    print("PASS python int overflow")

    # Python float ** raises OverflowError; converted code
    # must trap, not print inf.
    r = tool("convert_library", {"language": "python", "code":
             "def f(x: float) -> float:\n"
             "    return x ** 8\n"
             "if __name__ == \"__main__\":\n"
             "    print(f(f(f(100.0))))\n"})
    assert r["ok"], r
    ran = tool("run_ache", {"code": r["ache_code"]})
    assert ran["rc"] != 0, ran
    assert "inf" not in ran["stdout"], ran
    print("PASS python float pow overflow")

    hello = 'fn main() {\nprint("hi")\n}\n'
    assert tool("check_ache", {"code": hello})["ok"]
    assert not tool("check_ache",
                    {"code": "fn main() { print(nope) }"})["ok"]
    built = tool("build_ache", {"code": hello})
    assert built["ok"] and built["binary_bytes"] > 0, built
    assert built["backend"] == "native", built
    ran = tool("run_ache", {"code": hello})
    assert ran["rc"] == 0 and ran["stdout"] == "hi\n", ran
    assert ran["backend"] == "native", ran
    fmt = tool("format_ache", {"code": hello})
    assert fmt["ok"] and '    print("hi")' in fmt["code"], fmt
    exp = tool("explain_diagnostic",
               {"message": "error: unknown type 'map'"})
    assert exp["matched"] == "unknown type", exp
    blt = tool("list_builtins", {})
    assert blt["count"] == 142 and "gcd" in blt["builtins"], blt
    assert "is_symlink" in blt["builtins"] and "file_mode" in blt["builtins"] and "set_file_mode" in blt["builtins"] and "umask_set" in blt["builtins"], blt
    assert "rlimit_get" in blt["builtins"] and "rlimit_set" in blt["builtins"], blt
    assert "peak_rss_bytes" in blt["builtins"] and "cpu_time_ms" in blt["builtins"], blt
    assert "symlink_create" in blt["builtins"] and "fifo_create" in blt["builtins"], blt
    assert "map_get_opt" in blt["builtins"], blt
    assert "arena_mark" in blt["builtins"] and "arena_reset" in blt["builtins"] and "arena_promote" in blt["builtins"], blt
    ref = tool("language_reference", {"topic": "maps"})
    assert "map_get" in ref["text"], ref
    foot = tool("estimate_footprint", {"code": hello})
    assert foot["check_ok"] and foot["binary_bytes"] > 0, foot
    print("PASS all tools")

    # A malformed (non-object) request must not kill the server.
    proc.stdin.write("[]\n")
    proc.stdin.flush()
    resp = json.loads(proc.stdout.readline())
    assert resp["error"]["code"] == -32600, resp
    assert call("ping")["result"] == {}
    # A non-string tool name is an error reply, not a crash.
    for bad_name in (["x"], {"x": 1}):
        resp = call("tools/call",
                    {"name": bad_name, "arguments": {}})
        assert resp["error"]["code"] == -32602, resp
    assert call("ping")["result"] == {}
    # Deeply nested JSON reports a parse error, server lives.
    proc.stdin.write("[" * 200000 + "\n")
    proc.stdin.flush()
    resp = json.loads(proc.stdout.readline())
    assert resp["error"]["code"] == -32700, resp
    assert call("ping")["result"] == {}
    # A huge integer id hits Python's int digit limit in
    # json.loads (plain ValueError); parse error, lives.
    proc.stdin.write('{"jsonrpc":"2.0","id":' + "9" * 5000 +
                     ',"method":"ping"}\n')
    proc.stdin.flush()
    resp = json.loads(proc.stdout.readline())
    assert resp["error"]["code"] == -32700, resp
    assert call("ping")["result"] == {}
    # An overlong line is refused and drained; the next
    # request still parses.
    proc.stdin.write("x" * (16 * 1024 * 1024 + 1) + "\n")
    proc.stdin.flush()
    resp = json.loads(proc.stdout.readline())
    assert resp["error"]["code"] == -32700, resp
    assert call("ping")["result"] == {}
    # Lone surrogates come back as diagnostics, not exceptions.
    r = tool("convert_library",
             {"language": "python", "code": "# \ud800\nx = 1\n"})
    assert not r["ok"], r
    assert r["diagnostics"][0]["code"] == "unconvertible-source", r
    # Code strings may not import host files: check/build/run
    # refuse use "path" instead of reading it at compile time
    # outside the run sandbox. The word use in a string or
    # comment is not an import.
    for name in ("check_ache", "build_ache", "run_ache"):
        r = tool(name, {"code": "use \"/etc/passwd.ache\" as s\n"
                                "fn main() { print(1) }\n"})
        assert not r["ok"] and "imports are not accepted" in \
            r["stderr"], (name, r)
    r = tool("check_ache",
             {"code": "// use \"x.ache\" as x\n"
                      "fn main() { print(\"use \\\"y.ache\\\"\") }\n"})
    assert r["ok"], r
    # Wrong-typed tool arguments are errors, not internal errors.
    r = tool("check_ache", {"code": [1, 2]})
    assert not r["ok"] and "must be a string" in r["error"], r
    # Malformed radix literals and enum members are conversion
    # diagnostics, never converter crashes.
    for lang, code in (
            ("javascript", "function f() { return 0x; }"),
            ("javascript", "function f() { return 0b2; }"),
            ("javascript", "function f() { return 0o8; }"),
            ("c", "enum C { A = 1, 6B = 2 };\n"
                  "int f() { return A; }")):
        r = tool("convert_library", {"language": lang, "code": code})
        assert not r["ok"] and r["diagnostics"], (lang, code, r)
    print("PASS host-import refusal and converter diagnostics")
    # ... in every language, including ones whose tokenizer
    # skips the comment and used to crash the byte count
    # after a successful conversion.
    for lang, code in [
            ("javascript", "// \ud800\nconsole.log(1);\n"),
            ("go", "package main\n// \ud800\n"
                   "func main() { println(1) }\n"),
            ("rust", "// \ud800\n"
                     "fn main() { println!(\"{}\", 1); }\n"),
            ("c", "// \ud800\n#include <stdio.h>\n"
                  "int main(void) { return 0; }\n")]:
        r = tool("convert_library",
                 {"language": lang, "code": code})
        assert not r["ok"], (lang, r)
        assert r["diagnostics"][0]["code"] == \
            "unconvertible-source", (lang, r)
    r = tool("estimate_footprint", {"code": "# \ud800\n"})
    assert not r["ok"], r
    # Malformed JSON and invalid UTF-8 are answered with a
    # parse error, not silently swallowed (the client is
    # blocked waiting for a reply).
    for raw in (b"{bad json}\n", b"\xff\xfe\n",
                b'{"jsonrpc":"2.0","id":NaN,'
                b'"method":"ping"}\n'):
        proc.stdin.buffer.write(raw)
        proc.stdin.buffer.flush()
        resp = json.loads(proc.stdout.readline())
        assert resp["error"]["code"] == -32700, resp
        assert call("ping")["result"] == {}
    # A non-string/integer id is an invalid request; in
    # particular an overflowed float id must not be echoed
    # back as the invalid JSON token Infinity.
    for raw in (b'{"jsonrpc":"2.0","id":1e999,'
                b'"method":"ping"}\n',
                b'{"jsonrpc":"2.0","id":[1,2],'
                b'"method":"ping"}\n',
                b'{"jsonrpc":"2.0","id":null,'
                b'"method":"ping"}\n',
                b'{"jsonrpc":"2.0","id":true,'
                b'"method":"ping"}\n'):
        proc.stdin.buffer.write(raw)
        proc.stdin.buffer.flush()
        resp = json.loads(proc.stdout.readline())
        assert resp["error"]["code"] == -32600, resp
        assert call("ping")["result"] == {}
    # A string id still works.
    proc.stdin.write(json.dumps(
        {"jsonrpc": "2.0", "id": "abc", "method": "ping"})
        + "\n")
    proc.stdin.flush()
    resp = json.loads(proc.stdout.readline())
    assert resp["id"] == "abc" and resp["result"] == {}, resp
    print("PASS malformed request handling")
    proc.stdin.close()
    proc.wait(timeout=10)
    print("ALL MCP TESTS PASS")


if __name__ == "__main__":
    main()
