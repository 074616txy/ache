#!/usr/bin/env python3
"""Assemble the unified `ache build --target` program.

Each native target driver is a standalone Ache program
built by marker-slicing the shared parser, a format
writer, and the driver file (the recipes tests/run.sh
uses per target). This assembler concatenates all eight
drivers into one Ache program behind the dispatcher in
compiler/native/build.ache:

  parser (once, unrenamed)
  per target: writer slices + driver, with every
    top-level fn/let name prefixed (win_, mac_, ...)
  dispatcher (unrenamed, provides the single main)

Renaming is identifier-precise: strings and comments are
copied verbatim, and an identifier right after '.' is a
field name, never a top-level reference. The drivers'
house style makes this sound -- no local or parameter
shadows a top-level name -- and the assembler refuses to
assemble if that ever stops being true, if a chunk
declares a name twice, or if a chunk name collides with
the parser's names (other than main, which is prefixed
away). The output is deterministic plain Ache source;
compile it with the stage0 compiler (`ache build`) like any
driver. This is a build-time tool only: the shipped
binary is the assembled Ache program, and nothing at
run time shells out to a sibling driver.

Usage: assemble-build.py [repo-root] > ache-build.ache
"""

import re
import sys
from pathlib import Path

# target -> (prefix, [(file, start, end), ...], driver)
# start/end are line regexes replicating the awk slices
# in tests/run.sh: print from the first line matching
# start, stop before the first later line matching end.
# None means from the first line / to the last line.
TARGETS = [
    ("linux-x86_64", "x64", [
        ("compiler/check.ache",
         r"^// ---------- checker ----------", r"^fn main\(\)"),
        ("compiler/elf.ache", r"^let mut bytes",
         r"^// ---- the demo program"),
        ("compiler/elf.ache", r"^// ---- ELF writer",
         r"^fn main\(\)"),
    ], "compiler/native/lower.ache"),
    ("windows-x86_64", "win", [
        ("compiler/native/pe.ache", r"^let mut bytes",
         r"^// ---- the demo program"),
        ("compiler/native/pe.ache", r"^// ---- PE writer",
         r"^fn main\(\)"),
    ], "compiler/native/win.ache"),
    ("macos-arm64", "mac", [
        ("compiler/native/macho.ache", r"^let mut bytes",
         r"^// ---- the demo program"),
        ("compiler/native/macho.ache",
         r"^// ---- Mach-O writer", r"^fn main\(\)"),
    ], "compiler/native/mac.ache"),
    ("linux-arm64", "arm", [
        ("compiler/native/macho.ache", r"^let mut bytes",
         r"^// ---- the demo program"),
        ("compiler/native/armelf.ache",
         r"^// ---- ELF writer", r"^fn main\(\)"),
    ], "compiler/native/linux.ache"),
    ("wasm32-wasi", "wasi", [
        ("compiler/native/wasm.ache", r"^let mut bytes",
         r"^// ---- the demo program"),
        ("compiler/native/wasm.ache",
         r"^// ---- Wasm writer", r"^fn main\(\)"),
    ], "compiler/native/wasi.ache"),
    ("linux-riscv64", "riscv", [
        ("compiler/native/riscvelf.ache", r"^let mut bytes",
         r"^fn main\(\)"),
    ], "compiler/native/riscv.ache"),
    ("freebsd-x86_64", "bsd", [
        ("compiler/native/pe.ache", r"^let mut bytes",
         r"^// ---- imports"),
        ("compiler/native/bsdelf.ache",
         r"^// ---- ELF writer", r"^fn main\(\)"),
    ], "compiler/native/freebsd.ache"),
    ("android-arm64", "android", [
        ("compiler/native/macho.ache", r"^let mut bytes",
         r"^// ---- the demo program"),
        ("compiler/native/androidelf.ache",
         r"^// ---- ELF writer", r"^fn main\(\)"),
    ], "compiler/native/android.ache"),
]

DECL = re.compile(
    r"(?m)^(?:fn |let (?:mut )?)([A-Za-z_][A-Za-z0-9_]*)")
LOCAL = re.compile(
    r"(?m)^[ \t]+let (?:mut )?([A-Za-z_][A-Za-z0-9_]*)")
PARAMS = re.compile(
    r"(?m)^fn [A-Za-z_][A-Za-z0-9_]*\(([^)]*)\)")
IDENT = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")


def die(msg):
    sys.stderr.write("assemble-build: " + msg + "\n")
    sys.exit(1)


def slice_lines(text, start, end, where):
    lines = text.splitlines(keepends=True)
    out = []
    on = start is None
    started = on
    for line in lines:
        if not on and re.search(start, line):
            on = True
            started = True
        elif on and end is not None and started \
                and out and re.search(end, line):
            on = False
            break
        if on:
            out.append(line)
    if not started or not out:
        die("slice not found: " + where)
    return "".join(out)


def decl_names(text):
    return DECL.findall(text)


def check_chunk(text, target, parse_names):
    names = decl_names(text)
    seen = set()
    for n in names:
        if n in seen:
            die("%s: duplicate top-level name %s"
                % (target, n))
        seen.add(n)
    clash = (seen & parse_names) - {"main"}
    if clash:
        die("%s: names collide with parser: %s"
            % (target, ", ".join(sorted(clash))))
    if "compile_to" not in seen:
        die("%s: driver has no compile_to entry" % target)
    shadow = seen & set(LOCAL.findall(text))
    params = set()
    for group in PARAMS.findall(text):
        for p in group.split(","):
            p = p.strip()
            if p:
                params.add(p.split(":")[0].strip())
    shadow |= seen & params
    if shadow:
        die("%s: local/parameter shadows top-level: %s"
            % (target, ", ".join(sorted(shadow))))
    return seen


def rename(text, names, prefix):
    out = []
    i = 0
    n = len(text)
    prev = ""  # last non-space code character emitted
    while i < n:
        c = text[i]
        if text.startswith("//", i):
            j = text.find("\n", i)
            if j < 0:
                j = n
            out.append(text[i:j])
            i = j
        elif c == '"':
            j = i + 1
            while j < n:
                if text[j] == "\\":
                    j += 2
                    continue
                if text[j] == '"':
                    j += 1
                    break
                j += 1
            out.append(text[i:j])
            prev = '"'
            i = j
        elif c.isalpha() or c == "_":
            m = IDENT.match(text, i)
            word = m.group(0)
            if word in names and prev != ".":
                out.append(prefix + "_" + word)
            else:
                out.append(word)
            prev = word[-1]
            i = m.end()
        else:
            out.append(c)
            if not c.isspace():
                prev = c
            i += 1
    return "".join(out)


def main():
    root = Path(sys.argv[1]) if len(sys.argv) > 1 \
        else Path(__file__).resolve().parent.parent

    def read(rel):
        return (root / rel).read_text()

    parser = slice_lines(read("compiler/parse.ache"),
                         None, r"^fn main\(\)",
                         "compiler/parse.ache")
    parse_names = set(decl_names(parser))
    dispatcher = read("compiler/native/build.ache")
    disp_names = set(decl_names(dispatcher))
    clash = disp_names & parse_names
    if clash:
        die("dispatcher names collide with parser: %s"
            % ", ".join(sorted(clash)))

    parts = [
        "// Assembled by tools/assemble-build.py: parser,\n"
        "// eight prefixed target drivers, and the unified\n"
        "// build dispatcher. Do not edit; edit the driver\n"
        "// sources and reassemble.\n",
        parser,
    ]
    for target, prefix, slices, driver in TARGETS:
        chunk = []
        for rel, start, end in slices:
            chunk.append(slice_lines(
                read(rel), start, end,
                "%s [%s]" % (rel, target)))
        chunk.append(read(driver))
        text = "".join(chunk)
        names = check_chunk(text, target, parse_names)
        parts.append(
            "\n// ---- target %s (prefix %s_) ----\n"
            % (target, prefix))
        parts.append(rename(text, names, prefix))
    parts.append("\n// ---- unified dispatcher ----\n")
    parts.append(dispatcher)
    sys.stdout.write("".join(parts))


if __name__ == "__main__":
    main()
