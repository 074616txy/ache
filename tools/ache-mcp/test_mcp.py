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
        assert diff["identical"], (sample, diff)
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
    assert blt["count"] > 50 and "map_get" in blt["builtins"], blt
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
