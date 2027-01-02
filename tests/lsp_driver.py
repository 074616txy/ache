#!/usr/bin/env python3
"""Drive tools/ache-lsp over real LSP framing and pin its behavior.

Usage: lsp_driver.py <ache-seed-binary> <ache-fmt-binary>
Exits nonzero with a FAIL line on the first mismatch.
"""
import json
import os
import subprocess
import sys

SEED, FMT = sys.argv[1], sys.argv[2]
env = dict(os.environ, ACHE_BIN=os.path.abspath(SEED),
           ACHE_FMT=os.path.abspath(FMT))
p = subprocess.Popen([sys.executable, "tools/ache-lsp"],
                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env)


def send(obj):
    body = json.dumps(obj).encode("utf-8")
    p.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
    p.stdin.flush()


def read():
    headers = {}
    while True:
        line = p.stdout.readline()
        if not line:
            raise SystemExit("FAIL lsp: server closed stdout")
        line = line.strip()
        if not line:
            break
        k, v = line.split(b":", 1)
        headers[k.strip().lower()] = v.strip()
    n = int(headers[b"content-length"])
    return json.loads(p.stdout.read(n).decode("utf-8"))


def check(cond, what, got=None):
    if not cond:
        print("FAIL lsp:", what, "got:", got)
        p.kill()
        sys.exit(1)


URI = "file:///tmp/lsp-test.ache"
BAD = "fn main() -> int {\n    return y\n}\n"
GOOD = "struct Point { x: int, y: int }\n" \
       "enum Shape { Dot, Box(int) }\n" \
       "fn area(p: Point) -> int { return p.x * p.y }\n" \
       "fn main() -> int {\n    print(len(\"hi\"))\n    return 0\n}\n"

send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
      "params": {"capabilities": {"textDocument": {"documentSymbol":
                 {"hierarchicalDocumentSymbolSupport": True}}}}})
r = read()
caps = r["result"]["capabilities"]
check(caps["hoverProvider"] is True, "hover capability", caps)
check(caps["documentSymbolProvider"] is True, "symbol capability", caps)
check(caps["documentFormattingProvider"] is True, "fmt capability", caps)
check(caps["textDocumentSync"]["change"] == 1, "full sync", caps)
send({"jsonrpc": "2.0", "method": "initialized", "params": {}})

# diagnostics on open: undefined name, severity 1, source ache
send({"jsonrpc": "2.0", "method": "textDocument/didOpen",
      "params": {"textDocument": {"uri": URI, "languageId": "ache",
                                  "version": 1, "text": BAD}}})
r = read()
check(r["method"] == "textDocument/publishDiagnostics", "diag method", r)
diags = r["params"]["diagnostics"]
check(len(diags) == 1, "one diagnostic", diags)
check("undefined name 'y'" in diags[0]["message"], "diag message", diags)
check(diags[0]["severity"] == 1 and diags[0]["source"] == "ache",
      "diag severity/source", diags)
check(r["params"]["version"] == 1, "diag version echo", r["params"])

# fixing the buffer clears diagnostics
send({"jsonrpc": "2.0", "method": "textDocument/didChange",
      "params": {"textDocument": {"uri": URI, "version": 2},
                 "contentChanges": [{"text": GOOD}]}})
r = read()
check(r["params"]["diagnostics"] == [], "diagnostics cleared", r)
check(r["params"]["version"] == 2, "diag version 2", r["params"])

# hover on builtin len (line 4, inside "len")
send({"jsonrpc": "2.0", "id": 2, "method": "textDocument/hover",
      "params": {"textDocument": {"uri": URI},
                 "position": {"line": 4, "character": 11}}})
r = read()
check("len(x) -> int" in r["result"]["contents"]["value"],
      "builtin hover", r)

# hover on user declaration area (line 2 name) via a call site is not
# present; hover the declaration name itself
send({"jsonrpc": "2.0", "id": 3, "method": "textDocument/hover",
      "params": {"textDocument": {"uri": URI},
                 "position": {"line": 2, "character": 4}}})
r = read()
check("fn area" in r["result"]["contents"]["value"], "decl hover", r)

# hover on nothing -> null
send({"jsonrpc": "2.0", "id": 4, "method": "textDocument/hover",
      "params": {"textDocument": {"uri": URI},
                 "position": {"line": 5, "character": 0}}})
r = read()
check(r["result"] is None, "empty hover null", r)

# document symbols: struct, enum, fn, fn in order with kinds
send({"jsonrpc": "2.0", "id": 5, "method": "textDocument/documentSymbol",
      "params": {"textDocument": {"uri": URI}}})
r = read()
names = [(s["name"], s["kind"]) for s in r["result"]]
check(names == [("Point", 23), ("Shape", 10), ("area", 12),
                ("main", 12)], "symbols", names)
check(all("selectionRange" in s for s in r["result"]),
      "hierarchical symbols", r["result"])

# formatting a messy buffer returns one whole-document edit
send({"jsonrpc": "2.0", "method": "textDocument/didChange",
      "params": {"textDocument": {"uri": URI, "version": 3},
                 "contentChanges": [{"text": "fn   main( ) {\nlet x=1+2\n}\n"}]}})
r = read()  # diagnostics for messy (valid) buffer
send({"jsonrpc": "2.0", "id": 6, "method": "textDocument/formatting",
      "params": {"textDocument": {"uri": URI},
                 "options": {"tabSize": 4, "insertSpaces": True}}})
r = read()
edits = r["result"]
check(len(edits) == 1, "one formatting edit", edits)
check(edits[0]["newText"] == "fn main() {\n    let x = 1 + 2\n}\n",
      "formatted text", edits)

# unknown request -> -32601
send({"jsonrpc": "2.0", "id": 7, "method": "textDocument/rename",
      "params": {}})
r = read()
check(r["error"]["code"] == -32601, "unknown method error", r)

# didClose clears diagnostics
send({"jsonrpc": "2.0", "method": "textDocument/didClose",
      "params": {"textDocument": {"uri": URI}}})
r = read()
check(r["params"]["diagnostics"] == [], "close clears", r)

# malformed JSON body -> parse error reply, server keeps serving
body = b"{not json"
p.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
p.stdin.flush()
r = read()
check(r["error"]["code"] == -32700, "parse error reply", r)
# non-object body -> invalid request reply
body = b"[1, 2]"
p.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
p.stdin.flush()
r = read()
check(r["error"]["code"] == -32600, "invalid request reply", r)
# wrong-typed params still get a reply for the request id
send({"jsonrpc": "2.0", "id": 9, "method": "textDocument/hover",
      "params": "x"})
r = read()
check(r.get("id") == 9 and ("result" in r or "error" in r),
      "bad params answered", r)

# multi-file buffer: relative imports resolve beside the
# document, channel builtins hover, and pub/trait/let
# declarations are symbols. A missing import is a diagnostic,
# never a clean file.
import tempfile
proj = tempfile.mkdtemp(prefix="ache-lsp-proj-")
with open(os.path.join(proj, "lib.ache"), "w") as f:
    f.write("pub fn f() -> int { return 41 }\n")
main_uri = "file://" + os.path.join(proj, "main.ache")
main_text = ("use \"lib.ache\" as lib\n"
             "pub fn g() -> int { return lib.f() }\n"
             "let answer = 42\n"
             "fn main() { print(g() + 1) }\n")
send({"jsonrpc": "2.0", "method": "textDocument/didOpen",
      "params": {"textDocument": {"uri": main_uri, "version": 1,
                                  "text": main_text}}})
r = read()
check(r["params"]["diagnostics"] == [],
      "importing buffer is clean", r["params"]["diagnostics"])
check(sorted(os.listdir(proj)) == ["lib.ache"],
      "no temp buffer left in project", os.listdir(proj))
send({"jsonrpc": "2.0", "id": 10,
      "method": "textDocument/documentSymbol",
      "params": {"textDocument": {"uri": main_uri}}})
r = read()
names = [(s["name"], s["kind"]) for s in r["result"]]
check(names == [("g", 12), ("answer", 14),
                ("main", 12)], "pub/let symbols", names)
trait_uri = "file://" + os.path.join(proj, "trait.ache")
send({"jsonrpc": "2.0", "method": "textDocument/didOpen",
      "params": {"textDocument": {"uri": trait_uri, "version": 1,
                                  "text": "trait T { fn m(self: Self) -> int }\n"
                                          "fn main() { print(1) }\n"}}})
r = read()
send({"jsonrpc": "2.0", "id": 14,
      "method": "textDocument/documentSymbol",
      "params": {"textDocument": {"uri": trait_uri}}})
r = read()
names = [(s["name"], s["kind"]) for s in r["result"]]
check(names == [("T", 11), ("main", 12)], "trait symbol", names)
send({"jsonrpc": "2.0", "method": "textDocument/didChange",
      "params": {"textDocument": {"uri": main_uri, "version": 2},
                 "contentChanges": [{"text":
                     "use \"nope.ache\" as nope\n"
                     "fn main() { print(nope.f()) }\n"}]}})
r = read()
check(len(r["params"]["diagnostics"]) >= 1,
      "missing import diagnosed", r["params"]["diagnostics"])
chan_uri = "file://" + os.path.join(proj, "chan.ache")
send({"jsonrpc": "2.0", "method": "textDocument/didOpen",
      "params": {"textDocument": {"uri": chan_uri, "version": 1,
                                  "text": "send recv close\n"}}})
r = read()  # diagnostics (parse error) for the hover fixture
for i, col in enumerate((1, 6, 11)):
    send({"jsonrpc": "2.0", "id": 11 + i,
          "method": "textDocument/hover",
          "params": {"textDocument": {"uri": chan_uri},
                     "position": {"line": 0, "character": col}}})
    r = read()
    check(r["result"] is not None, "channel builtin hover", r)
# deeply nested JSON body -> parse error, server keeps serving
body = b"[" * 100000 + b"]" * 100000
p.stdin.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
p.stdin.flush()
r = read()
check(r["error"]["code"] == -32700, "deep json parse error", r)

send({"jsonrpc": "2.0", "id": 8, "method": "shutdown", "params": None})
r = read()
check(r["result"] is None, "shutdown null", r)
send({"jsonrpc": "2.0", "method": "exit"})
rc = p.wait(timeout=10)
check(rc == 0, "exit code 0 after shutdown", rc)
print("PASS lsp framing, diagnostics, hover, symbols, formatting")
