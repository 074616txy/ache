#!/usr/bin/env python3
"""Grammar test for the Ache VS Code extension.

Validates the TextMate grammar, the manifest, the language
configuration, and the snippets as strict JSON; checks that every
path the manifest points at exists; then tokenizes the fixture
files with a simplified TextMate engine and asserts the scopes in
manifest.json.

This is not a full Oniguruma/TextMate implementation: patterns must
stay in the subset Python's `re` and Oniguruma agree on, includes
must be `#name` or `$self`, and there are no injection grammars or
while patterns. The checker errors out on anything outside that
subset instead of silently skipping it.

Exit codes: 0 pass, 1 assertion or grammar failure, 2 usage/IO.
"""

import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
EXT = os.path.dirname(HERE)
GRAMMAR = os.path.join(EXT, "syntaxes", "ache.tmLanguage.json")
MANIFEST = os.path.join(HERE, "manifest.json")

# Constructs Python re would mistranslate or reject confusingly.
REJECT = [
    (r"\\G", r"\G anchor"),
    (r"\(\?>", "atomic group"),
    (r"\(\?P?<[A-Za-z_][A-Za-z0-9_]*>", "named group (use plain captures)"),
    (r"\\p\{", r"\p{...} unicode class"),
    (r"[*+?}]\+", "possessive quantifier"),
]


class Fail(Exception):
    pass


def load_json(path):
    def no_dupes(pairs):
        obj = {}
        for key, value in pairs:
            if key in obj:
                raise Fail(f"{path}: duplicate key {key!r}")
            obj[key] = value
        return obj

    with open(path, encoding="utf-8") as f:
        return json.load(f, object_pairs_hook=no_dupes)


def compile_pattern(pattern, where):
    for regex, label in REJECT:
        if re.search(regex, pattern):
            raise Fail(f"{where}: unsupported construct {label} in {pattern!r}")
    try:
        compiled = re.compile(pattern)
    except re.error as e:
        raise Fail(f"{where}: bad regex {pattern!r}: {e}")
    if compiled.match("") is not None and compiled.match("").end() == 0:
        # Zero-width at empty input would stall the tokenizer. The
        # string end rule ("|(?=$)) is fine: it only matches empty
        # at end of line, which the tokenizer handles by popping.
        if pattern not in ('"|(?=$)',):
            raise Fail(f"{where}: pattern can match empty: {pattern!r}")
    return compiled


class Rule:
    def __init__(self, raw, grammar, where):
        self.where = where
        self.name = raw.get("name")
        self.match = None
        self.begin = None
        self.end = None
        self.inner = []
        self.captures = {}
        if "match" in raw and ("begin" in raw or "end" in raw):
            raise Fail(f"{where}: rule has both match and begin/end")
        if "match" in raw:
            self.match = compile_pattern(raw["match"], where)
        elif "begin" in raw and "end" in raw:
            self.begin = compile_pattern(raw["begin"], where)
            self.end = compile_pattern(raw["end"], where)
            self.inner = flatten(raw.get("patterns", []), grammar, where)
        else:
            raise Fail(f"{where}: rule needs match or begin+end: {raw!r}")
        for key in ("captures", "beginCaptures", "endCaptures"):
            for num, cap in (raw.get(key) or {}).items():
                if not num.isdigit():
                    raise Fail(f"{where}: capture key {num!r} is not numeric")
                sub = []
                if cap.get("patterns"):
                    sub = flatten(cap["patterns"], grammar, where)
                self.captures.setdefault(key, {})[int(num)] = (
                    cap.get("name"),
                    sub,
                )
        if self.name and not re.match(r"^[a-z][\w-]*(\.[\w-]+)*$", self.name):
            raise Fail(f"{where}: malformed scope name {self.name!r}")


def flatten(patterns, grammar, where, depth=0):
    if depth > 20:
        raise Fail(f"{where}: include expansion too deep (cycle?)")
    rules = []
    repo = grammar.get("repository", {})
    for i, raw in enumerate(patterns):
        here = f"{where}[{i}]"
        if "include" in raw:
            inc = raw["include"]
            if inc == "$self":
                rules.extend(flatten(grammar["patterns"], grammar, here, depth + 1))
            elif inc.startswith("#") and inc[1:] in repo:
                rules.extend(
                    flatten(repo[inc[1:]].get("patterns", []), grammar, here, depth + 1)
                )
            else:
                raise Fail(f"{here}: unresolvable include {inc!r}")
        else:
            rules.append(Rule(raw, grammar, here))
    return rules


def tokenize_line(line, rules, stack):
    """Return [(start, end, scope_stack_tuple)] for one line.

    stack holds open begin/end contexts as (rule, scopes) and is
    mutated; Ache strings and comments do not span lines, but the
    mechanism is generic.
    """
    spans = []
    pos = 0
    base = ("source.ache",)

    def scopes_now():
        out = list(base)
        for rule, _ in stack:
            if rule.name:
                out.append(rule.name)
        return tuple(out)

    def emit(start, end, scopes):
        if end > start:
            spans.append((start, end, scopes))

    def emit_captures(match, rule, key, scopes):
        for num, (name, sub) in sorted(rule.captures.get(key, {}).items()):
            if num > (match.lastindex or 0) and num != 0:
                continue
            try:
                s, e = match.span(num)
            except IndexError:
                continue
            if s < 0:
                continue
            inner_scopes = scopes + ((name,) if name else ())
            if sub:
                # Re-tokenize the captured text with the sub-rules.
                text = match.group(num)
                sub_stack = []
                for ss, se, sscopes in tokenize_line(text, sub, sub_stack):
                    if len(sscopes) > 1:
                        emit(s + ss, s + se, inner_scopes + sscopes[1:])
            else:
                emit(s, e, inner_scopes)

    while pos <= len(line):
        if stack:
            context_rule = stack[-1][0]
            candidates = [(context_rule.end, "end", context_rule)]
            candidates += [(r.match or r.begin, "rule", r) for r in context_rule.inner]
        else:
            candidates = [(r.match or r.begin, "rule", r) for r in rules]

        best = None
        for order, (regex, kind, rule) in enumerate(candidates):
            m = regex.search(line, pos)
            if not m:
                continue
            # Earliest start wins; ties: end pattern first, then order.
            rank = (m.start(), 0 if kind == "end" else 1, order)
            if best is None or rank < best[0]:
                best = (rank, m, kind, rule)
        if best is None:
            emit(pos, len(line), scopes_now())
            break
        _, m, kind, rule = best
        if m.start() > pos:
            emit(pos, m.start(), scopes_now())
        if kind == "end":
            emit(m.start(), m.end(), scopes_now())
            emit_captures(m, rule, "endCaptures", scopes_now())
            stack.pop()
            pos = m.end()
            if m.end() == m.start():
                # Zero-width end (unterminated string at EOL): the
                # context is popped; do not loop on the same spot.
                if pos >= len(line):
                    break
            continue
        if rule.match is not None:
            scopes = scopes_now() + ((rule.name,) if rule.name else ())
            emit(m.start(), m.end(), scopes)
            emit_captures(m, rule, "captures", scopes_now())
            pos = m.end()
            if m.end() == m.start():
                raise Fail(f"zero-width match at {pos} in {line!r} via {rule.where}")
        else:
            scopes = scopes_now() + ((rule.name,) if rule.name else ())
            emit(m.start(), m.end(), scopes)
            emit_captures(m, rule, "beginCaptures", scopes_now())
            stack.append((rule, scopes))
            pos = m.end()
        if pos > len(line):
            break
    return spans


def scope_at(spans, col):
    """Innermost scope stack covering col; later spans win (captures)."""
    found = ("source.ache",)
    for start, end, scopes in spans:
        if start <= col < end:
            found = scopes
    return found


def check_manifest_paths():
    pkg = load_json(os.path.join(EXT, "package.json"))
    if pkg.get("main") != "./extension.js":
        raise Fail("package.json: main must be ./extension.js")
    if not os.path.isfile(os.path.join(EXT, "extension.js")):
        raise Fail("extension.js missing")
    contrib = pkg.get("contributes", {})
    langs = contrib.get("languages", [])
    if not any(
        lang.get("id") == "ache" and ".ache" in lang.get("extensions", [])
        for lang in langs
    ):
        raise Fail("package.json: no ache language with .ache extension")
    for section in ("grammars", "snippets"):
        for entry in contrib.get(section, []):
            rel = entry.get("path", "")
            if not os.path.isfile(os.path.join(EXT, rel)):
                raise Fail(f"package.json: {section} path {rel} does not exist")
    for lang in langs:
        rel = lang.get("configuration")
        if rel and not os.path.isfile(os.path.join(EXT, rel)):
            raise Fail(f"package.json: language configuration {rel} missing")
    load_json(os.path.join(EXT, "language-configuration.json"))
    snippets = load_json(os.path.join(EXT, "snippets", "ache.json"))
    if not snippets:
        raise Fail("snippets/ache.json is empty")
    for name, snip in snippets.items():
        if not snip.get("prefix") or not snip.get("body"):
            raise Fail(f"snippet {name!r} lacks prefix or body")


def main(argv):
    if len(argv) > 2:
        print(__doc__, file=sys.stderr)
        return 2
    grammar_path = argv[1] if len(argv) == 2 else GRAMMAR
    try:
        check_manifest_paths()
        grammar = load_json(grammar_path)
        if grammar.get("scopeName") != "source.ache":
            raise Fail("grammar scopeName must be source.ache")
        if not grammar.get("patterns"):
            raise Fail("grammar has no patterns")
        rules = flatten(grammar["patterns"], grammar, "patterns")
        manifest = load_json(MANIFEST)
        assertions = manifest.get("assertions", [])
        if not assertions:
            raise Fail("manifest has no assertions")

        cache = {}
        failures = []
        for a in assertions:
            rel = a["file"]
            if rel not in cache:
                path = os.path.join(HERE, rel)
                with open(path, encoding="utf-8") as f:
                    lines = f.read().splitlines()
                tokenized = []
                stack = []
                for line in lines:
                    tokenized.append(tokenize_line(line, rules, stack))
                cache[rel] = (lines, tokenized)
            lines, tokenized = cache[rel]
            lineno = a["line"]
            if not (1 <= lineno <= len(lines)):
                failures.append(f"FAIL {rel}:{lineno} line out of range")
                continue
            line = lines[lineno - 1]
            text = a["text"]
            occurrence = a.get("occurrence", 1)
            start = -1
            for _ in range(occurrence):
                start = line.find(text, start + 1)
                if start < 0:
                    break
            if start < 0:
                failures.append(
                    f"FAIL {rel}:{lineno} {text!r} occurrence {occurrence} "
                    f"not found in {line!r}"
                )
                continue
            spans = tokenized[lineno - 1]
            expected = a["scope"]
            bad = None
            for col in range(start, start + len(text)):
                stack_scopes = scope_at(spans, col)
                if not any(
                    s == expected or s.startswith(expected + ".")
                    for s in stack_scopes
                ):
                    bad = (col, stack_scopes)
                    break
                if a.get("not_scope") and any(
                    s == a["not_scope"] or s.startswith(a["not_scope"] + ".")
                    for s in stack_scopes
                ):
                    bad = (col, stack_scopes)
                    break
            if bad:
                failures.append(
                    f"FAIL {rel}:{lineno} {text!r} expected {expected}, "
                    f"got {list(bad[1])} at column {bad[0]} in {line!r}"
                )
        if failures:
            for failure in failures:
                print(failure)
            print(f"grammar check: {len(failures)} failure(s)")
            return 1
        print(
            f"PASS vscode grammar: {len(assertions)} assertions, "
            f"{len(cache)} fixtures"
        )
        return 0
    except Fail as e:
        print(f"FAIL vscode grammar: {e}")
        return 1
    except OSError as e:
        print(f"grammar check IO error: {e}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
