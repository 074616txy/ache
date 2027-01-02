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
    ]
    for src in py_regressions:
        diff = tool("differential_test",
                    {"language": "python", "code": src})
        assert diff["identical"], diff
    print("PASS python silent-mistranslation regressions")

    # Python refusals for the classes with no exact bridge:
    # never emit silently-wrong code for these.
    py_bad = [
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
        ("if __name__ == \"__main__\":\n"
         "    print(\"hi\".split(\"\"))\n", "empty-separator"),
        ("if __name__ == \"__main__\":\n"
         "    x = 1\n"
         "    x = \"hi\"\n", "type-change"),
    ]
    for code, want_code in py_bad:
        r = tool("convert_library",
                 {"language": "python", "code": code})
        assert not r["ok"], r
        codes = [d["code"] for d in r["diagnostics"]]
        assert want_code in codes, (want_code, r)
    print("PASS python refusal diagnostics")

    hello = 'fn main() {\nprint("hi")\n}\n'
    assert tool("check_ache", {"code": hello})["ok"]
    assert not tool("check_ache",
                    {"code": "fn main() { print(nope) }"})["ok"]
    built = tool("build_ache", {"code": hello})
    assert built["ok"] and built["binary_bytes"] > 0, built
    ran = tool("run_ache", {"code": hello})
    assert ran["rc"] == 0 and ran["stdout"] == "hi\n", ran
    fmt = tool("format_ache", {"code": hello})
    assert fmt["ok"] and '    print("hi")' in fmt["code"], fmt
    exp = tool("explain_diagnostic",
               {"message": "error: unknown type 'map'"})
    assert exp["matched"] == "unknown type", exp
    blt = tool("list_builtins", {})
    assert blt["count"] == 123 and "gcd" in blt["builtins"], blt
    ref = tool("language_reference", {"topic": "maps"})
    assert "map_get" in ref["text"], ref
    foot = tool("estimate_footprint", {"code": hello})
    assert foot["check_ok"] and foot["binary_bytes"] > 0, foot
    print("PASS all tools")
    proc.stdin.close()
    proc.wait(timeout=10)
    print("ALL MCP TESTS PASS")


if __name__ == "__main__":
    main()
