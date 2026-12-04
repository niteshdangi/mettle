#!/usr/bin/env python3
"""Bespoke compiler probes that are not plain run/fail programs.

  syntax      lexer/syntax-tree/recovery/diagnostic-budget checks through `mettle tokens|syntax|check`
  fast-math   LLVM floating-point flag inspection of
              tests/source/run/machine-numeric-explicit-function-and-module-relaxations.mt
  broken-pipe `print` to a closed stdout: SIGPIPE under the default disposition,
              a quiet exit status 141 when SIGPIPE is ignored
  sanitizers  ASan heap-overflow and TSan data-race checks on emitted Mettle
              programs
  selfhost-lexer  compare a compiled Mettle lexer (--seed) with bootstrap tokens
  selfhost-parser  compare the Mettle parser core with bootstrap syntax
  selfhost-unicode  Unicode 16.0 NFC/XID conformance through the native fixture
"""

import argparse
import fcntl
import hashlib
import json
import os
import platform
import re
import resource
import shutil
import signal
import subprocess
import tempfile
import time
from pathlib import Path

import processes

ROOT = Path(__file__).resolve().parent


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def run_suite(mode, executable, directory, seed=None, case_filter=None, ucd_dir=None,
              keep_artifacts=False):
    report = Path(directory).resolve() / mode
    configured_cache = os.environ.get("METTLE_CACHE_DIR")
    if configured_cache:
        bootstrap_cache = Path(configured_cache).resolve()
        root = bootstrap_cache.with_name(bootstrap_cache.name + "-probes")
    else:
        cache_home = Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache")
        checkout = hashlib.sha256(os.fsencode(ROOT.parent)).hexdigest()
        root = (cache_home / "mettle-probes" / checkout).resolve()
        bootstrap_cache = root / "bootstrap"
    lane = root / mode
    lane.mkdir(parents=True, exist_ok=True)
    with (lane / "lease").open("a") as lease:
        fcntl.flock(lease, fcntl.LOCK_EX)
        report.mkdir(parents=True, exist_ok=True)
        scratch = lane / "work"
        if scratch.exists():
            shutil.rmtree(scratch)
        if keep_artifacts:
            work = Path(tempfile.mkdtemp(prefix="artifacts-", dir=report))
        else:
            work = scratch
            work.mkdir()
        try:
            temporary = work / "tmp"
            temporary.mkdir()
            environment = {**os.environ, "TMPDIR": str(temporary),
                           "METTLE_CACHE_DIR": str(bootstrap_cache)}
            _run_suite(mode, executable, work, report, environment, str(root / "native"),
                       lease.fileno(), seed, case_filter, ucd_dir, keep_artifacts)
        finally:
            if not keep_artifacts:
                shutil.rmtree(work)


def _run_suite(mode, executable, directory, report, environment, native_cache, lease,
               seed, case_filter, ucd_dir, keep_artifacts):
    executable = str(Path(executable).resolve())
    native_executable = str(Path(seed).resolve()) if seed else None
    evidence = {"scope": "Source regressions through the initial I06 machine boundary; not full language or release qualification",
                "status": "in_progress", "mode": mode, "compiler_sha256": digest(executable),
                "host": platform.platform(), "commands": [], "cases": []}
    if case_filter:
        evidence["case_filter"] = case_filter
    if keep_artifacts:
        evidence["artifacts"] = str(directory)

    def selected(name):
        return not case_filter or re.search(case_filter, name)

    def run(arguments, expected=0, env=None, input_text=None, memory_limit=None):
        def constrain_memory():
            resource.setrlimit(resource.RLIMIT_AS, (memory_limit, memory_limit))

        begin = time.perf_counter()
        if arguments[0] == executable and arguments[1:2] in (["build"], ["check"]):
            arguments = [*arguments, "--standalone"]
        child_env = {**environment, **(env or {})}
        if arguments[0] == native_executable and native_executable != executable:
            child_env["METTLE_CACHE_DIR"] = native_cache
        result = processes.run(arguments, text=True, capture_output=True, env=child_env,
                               input=input_text, pass_fds=(lease,),
                               preexec_fn=constrain_memory if memory_limit else None)
        evidence["commands"].append({"command": list(map(str, arguments)),
                                    "exit_status": result.returncode,
                                    "elapsed_seconds": time.perf_counter() - begin,
                                    "stdout": result.stdout, "stderr": result.stderr})
        if (expected == "trap" and result.returncode != -signal.SIGABRT) or (
                expected != "trap" and result.returncode != expected):
            raise AssertionError(f"{arguments!r}: expected {expected}, got {result.returncode}\n"
                                 f"{result.stdout}{result.stderr}")
        return result

    def source(name, text):
        path = directory / (name + ".mt")
        path.write_text(text)
        return path

    def selfhost_lexer():
        import random

        native = str(Path(seed).resolve())
        evidence["scope"] = "Self-hosted lexer token/diagnostic parity; not parser or compiler qualification"
        evidence["seed_sha256"] = digest(native)
        valid = {
            "empty": b"",
            "trivia": b" \t\v\f\r\n// cafe\xc3\xa9\r/* outer /* inner */ done */\n",
            "numbers": b"1..3 1..=3 1.5e+3 2f32 3.25 1e-9 0xff 0o77 0b10 tuple.0.1 tuple. /*x*/ 0.1",
            "symbols": b"... ..= >>= <<= == != <= >= && || += -= *= /= %= &= |= ^= << >> -> => ?. ?? (){}[],;:+-*/%!=<>&|^.?@$",
            "text": b'"" "a\\\"b\\\\c" b"hello" """\n  a"b\n  """ `type`',
            "format": b'f"plain" f"{{x}} {value}" f"{ { 1 } }" f"{f"{2}"}" f"{"}"}" f"{{x}}\\\""',
            "characters": "'a' '\\n' '\\u{10ffff}' '\\u{0}' '\\u{d7ff}' '\\u{e000}' '\u00e9' '\U0001f600' b'a' b'\\xFF' b'\\0'".encode(),
        }
        invalid = {
            "utf8-leading": b"\xff",
            "utf8-truncated": b"//\n\xf0\x9f",
            "utf8-overlong": b"\xe0\x80\x80",
            "utf8-surrogate": b"\xed\xa0\x80",
            "utf8-range": b"\xf4\x90\x80\x80",
            "comment-eof": b"/* outer /* inner */",
            "block-eof": b'"""\ntext',
            "block-inline": b'"""text"""',
            "block-byte": b'b"""\na\n"""',
            "raw-removed": b'br#"text"#',
            "text-newline": b'"text\r\nnext',
            "backtick-eof": b"`bad",
            "backtick-empty": b"``",
            "backtick-contents": b"`two words`",
            "format-brace": b'f"text } tail"',
            "format-hole-eof": b'f"{value',
            "format-newline": b'f"{value\nnext',
            "diagnostic-column": '// previous line\n\t"\u00e9" ~'.encode(),
            "diagnostic-budget": b"~" * 140,
        }
        bad_characters = (b"''", b"'ab'", b"'\\q'", b"'\\u{}'", b"'\\u{gg}'",
                          b"'\\u{1234567}'", b"'\\u{d800}'", b"'\\u{110000}'",
                          b"'\\u1234'", b"'\\x41'", b"'\\'", b"'abc\n",
                          b"b''", b"b'\\x0'", b"b'\\xgg'", b"b'\\u{41}'",
                          "b'\u00e9'".encode())
        for i, literal in enumerate(bad_characters):
            invalid[f"character-{i}"] = literal
        cases = [(name, data, 0) for name, data in valid.items()]
        cases += [(name, data, 1) for name, data in invalid.items()]
        rng = random.Random(0)
        for i in range(64):
            cases.append((f"mixed-{i}", b"\x00" + bytes(rng.randrange(128) for _ in range(128)), 1))
        for path in sorted((ROOT.parent / "compiler").rglob("*.mt")):
            cases.append(("compiler-" + "-".join(path.relative_to(ROOT.parent / "compiler").parts),
                          path.read_bytes(), 0))
        for name, data, expected in cases:
            if not selected(name):
                continue
            path = directory / (name + ".mt")
            path.write_bytes(data)
            reference = run([executable, "tokens", str(path)], expected)
            actual = run([native, "tokens", str(path)], expected)
            wanted = json.loads(reference.stdout)["tokens"]
            found = json.loads(actual.stdout)["tokens"]
            if found != wanted:
                mismatch = next((i for i, pair in enumerate(zip(found, wanted)) if pair[0] != pair[1]),
                                min(len(found), len(wanted)))
                raise AssertionError(f"{name}: token {mismatch}: {found[mismatch:mismatch + 1]} != {wanted[mismatch:mismatch + 1]}")
            assert actual.stdout == reference.stdout, f"{name}: token JSON output differs"
            assert actual.stderr == reference.stderr, f"{name}: diagnostics differ\n{actual.stderr}\n{reference.stderr}"
            reference_diagnostics = re.findall(r":(\d+):(\d+): error\[(\w+)\]: ([^\n]*)", reference.stderr)
            if name.startswith("character-"):
                raw = run([native, str(path)], expected)
                spans = re.findall(r"error\[\w+\] (\d+):(\d+) ", raw.stderr)
                assert spans and all(int(begin) == 0 and int(end) == len(data.rstrip(b"\n")) for begin, end in spans), raw.stderr
            evidence["cases"].append({"name": name, "source_sha256": digest(path),
                                      "tokens": len(found), "diagnostics": len(reference_diagnostics)})

        for name, path, expected in (("package-directory", directory, 2),
                                     ("package-manifest", directory / "package.mettle", 2),
                                     ("missing-source", directory / "missing.mt", 1)):
            if not selected(name):
                continue
            reference = run([executable, "tokens", str(path)], expected)
            actual = run([native, "tokens", str(path)], expected)
            assert (actual.stdout, actual.stderr) == (reference.stdout, reference.stderr), name
            evidence["cases"].append({"name": name})

        unicode_words = {
            "unicode-scripts": ["αβ", "cafe\u0301", "_नमस्ते", "变量", "𐐀𐐨", "𮯰"],
            "unicode-quoted": ["`λ`", "`cafe\u0301`", "`type`"],
            "unicode-mixed": ["asciiλ123", "a\u0301_９", "\u2118x", "a\u200cx"],
        }
        for name, words in unicode_words.items():
            if not selected(name):
                continue
            data = " ".join(words).encode()
            wanted, at = [], 0
            for index, word in enumerate(words):
                encoded = word.encode()
                wanted.append((10 if word.startswith("`") else 0, at, at + len(encoded)))
                at += len(encoded)
                if index + 1 < len(words):
                    wanted.append((3, at, at + 1))
                    at += 1
            wanted.append((6, at, at))
            path = directory / (name + ".mt")
            path.write_bytes(data)
            actual = run([native, str(path)])
            assert [tuple(map(int, line.split())) for line in actual.stdout.splitlines()] == wanted, actual.stdout
            assert not actual.stderr, actual.stderr
            evidence["cases"].append({"name": name, "source_sha256": digest(path), "tokens": len(wanted)})
        for name, text, spans in (("unicode-leading-mark", "\u0301name", [(0, 2)]),
                                   ("unicode-symbol", "α😀β", [(2, 6)]),
                                   ("unicode-17", "\U00011db0", [(0, 4)]),
                                   ("unicode-quoted-mark", "`\u0301name`", [(0, 8)]),
                                   ("unicode-quoted-space", "`λ name`", [(0, 9)])):
            if not selected(name):
                continue
            path = source(name, text)
            actual = run([native, str(path)], 1)
            found = re.findall(r"error\[lex\] (\d+):(\d+) ([^\n]*)", actual.stderr)
            assert [(int(begin), int(end)) for begin, end, _ in found] == spans, (name, actual.stderr)
            message = "backtick contents must be an identifier" if "quoted" in name else "character is not permitted at the start of an identifier"
            assert all(item[2] == message for item in found), actual.stderr
            evidence["cases"].append({"name": name, "source_sha256": digest(path), "diagnostics": len(found)})

    def selfhost_unicode():
        native = str(Path(seed).resolve())
        evidence["scope"] = "Unicode 16.0 NFC conformance, exhaustive XID scalar comparison and token/parser identity integration"
        evidence["seed_sha256"] = digest(native)
        data = Path(ucd_dir).resolve()
        inputs = {"NormalizationTest.txt": "d811971453e7075e1ad56fb1b301eece5aa80757b81f6156e74a1bfb3ae5ceb1",
                  "DerivedCoreProperties.txt": "39d35161f2954497f69e08bdb9e701493f476a3d30222de20028feda36c1dabd"}
        for name, expected in inputs.items():
            assert digest(data / name) == expected, name + ": not the pinned Unicode 16.0 input"
        actual = run([native, str(data / "NormalizationTest.txt"), str(data / "DerivedCoreProperties.txt")])
        match = re.fullmatch(r"normalization (\d+)\nxid 1114112\nnfc-singletons 1112064\nintegration passed\n", actual.stdout)
        assert match and int(match[1]) == 19965, actual.stdout
        assert not actual.stderr, actual.stderr
        evidence["cases"].append({"name": "unicode-conformance", "normalization_rows": int(match[1]),
                                  "xid_codepoints": 1114112, "nfc_scalar_coverage": 1112064, "inputs": inputs})

    def selfhost_parser():
        native = str(Path(seed).resolve())
        evidence["scope"] = "Self-hosted selected grammar: structural syntax, lossless tokens, recovery and limits; no semantic or expansion qualification"
        evidence["seed_sha256"] = digest(native)
        if selected("source-limit"):
            path = directory / "source-limit.mt"
            with path.open("wb") as file:
                file.truncate(1 << 32)
            try:
                memory_limit = None if os.environ.get("ASAN_OPTIONS") else 96 * 1024 * 1024
                control = source("source-limit-control", "fn main() { 0 }\n")
                for command in ([], ["syntax"]):
                    run([native, *command, str(control)], memory_limit=memory_limit)
                    result = run([native, *command, str(path)], 1, memory_limit=memory_limit)
                    assert not result.stdout, result.stdout
                    assert result.stderr == "error[limit] 0:0 source file must be smaller than 4 GiB\n", result.stderr
                evidence["cases"].append({"name": "source-limit", "source_bytes": path.stat().st_size,
                                          "memory_limit": memory_limit})
            finally:
                path.unlink()
        kinds = {0: "integer", 1: "boolean", 2: "unit", 3: "name", 4: "group",
                 5: "unary", 6: "binary", 7: "call", 8: "block", 9: "if",
                 10: "binding", 11: "assign", 12: "return", 13: "while",
                 14: "loop", 15: "break", 16: "continue", 17: "field",
                 25: "tuple", 26: "array", 27: "index", 28: "range",
                 30: "coalesce", 31: "character", 32: "text", 34: "floating", 35: "cast"}
        textual = {"integer", "floating", "boolean", "character", "text", "name", "unary", "binary", "coalesce", "range", "assign", "binding", "field"}

        def inspect_native(result, data):
            nodes, edges, tokens = [], [], []
            for line in result.stdout.splitlines():
                fields = line.split()
                if fields[0] == "node":
                    index, kind, begin, end, first, last, operation, semicolon = fields[1:]
                    assert int(index) == len(nodes), line
                    nodes.append((kind, *map(int, (begin, end, first, last, operation, semicolon))))
                elif fields[0] == "edge":
                    edges.append(int(fields[1]))
                elif fields[0] == "token":
                    tokens.append(tuple(map(int, fields[1:])))
                else:
                    raise AssertionError(line)
            for index, (kind, begin, end, first, last, operation, semicolon) in enumerate(nodes):
                assert 0 <= begin <= end <= len(data), (kind, begin, end)
                assert 0 <= first <= last <= len(edges), (kind, first, last)
                assert operation == -1 or 0 <= operation < len(tokens), (kind, operation)
                for child in edges[first:last]:
                    assert 0 <= child < index, (kind, child, index)
                    assert begin <= nodes[child][1] <= nodes[child][2] <= end, (kind, nodes[child])
            if nodes:
                assert nodes[-1][0] == "module", nodes[-1]
                seen, work = set(), [len(nodes) - 1]
                while work:
                    index = work.pop()
                    assert index not in seen, "syntax nodes have multiple parents"
                    seen.add(index)
                    work.extend(edges[nodes[index][3]:nodes[index][4]])
                assert len(seen) == len(nodes), "orphaned syntax nodes"
            return nodes, edges, tokens

        def native_shape(index, nodes, edges, tokens, data):
            kind, begin, end, first, last, operation, semicolon = nodes[index]
            children = edges[first:last]
            text = data[begin:end].decode()
            if kind == "generic-apply":
                base = native_shape(children[0], nodes, edges, tokens, data)
                return (base[0], base[1], bool(semicolon), base[3])
            if kind == "binding":
                text = data[nodes[children[0]][1]:nodes[children[0]][2]].decode().strip('`')
                children = [child for child in children[1:] if nodes[child][0] != "type" and not nodes[child][0].startswith("type-")]
            elif kind == "field":
                text = data[nodes[children[-1]][1]:nodes[children[-1]][2]].decode().strip('`')
                children = children[:-1]
            elif kind == "call":
                children = children[:1] + edges[nodes[children[1]][3]:nodes[children[1]][4]]
            elif kind == "cast":
                children = children[:1]
            elif kind in {"unary", "binary", "coalesce", "range", "assign"}:
                token = tokens[operation]
                text = data[token[1]:token[2]].decode()
            if kind == "repeat":
                kind = "array"
            if kind == "byte":
                kind = "character"
            if kind == "name":
                text = text.strip('`')
            return (kind, text if kind in textual else "", bool(semicolon),
                    [native_shape(child, nodes, edges, tokens, data) for child in children])

        def reference_shape(node):
            kind = kinds[node["kind"]]
            if kind == "name" and "::" in node["text"]:
                parts = node["text"].split("::")
                shape = ("name", parts[0], False, [])
                for part in parts[1:]:
                    shape = ("field", part, False, [shape])
                return (shape[0], shape[1], node["semicolon"], shape[3])
            return (kind, node["text"] if kind in textual else "", node["semicolon"],
                    [reference_shape(child) for child in node["children"]])

        accepted = {
            "declarations": "fn add(read a: i32, mut b: Other,): i32\n{ a + b }\nfn main() { add(first, second) }\n",
            "precedence": "1 + 2 * 3 << 1 == 14 && !false || true",
            "association": "a - b - c ?? d ?? e",
            "unary-cast": "-value as i32 + *read other",
            "group": "(1 + 2) * (3 - 4)",
            "tuple-index": "(1, 2,).0 + values[2]",
            "calls": "object.method(1, other(2, 3),)[index].field",
            "array": "[1, 2, 3,][0]",
            "repeat": "[42; count]",
            "ranges": "(1..3, ..4, 5.., .., 1..=3)",
            "literals": "(1.25e+3, 'x', b'\\xff', \"a\\n\", \"\"\"\n  block\n  \"\"\", b\"bytes\")",
            "bindings": "let value: i32 = 2\nvar count = value\ncount += 3\nlet _ = other()\ncount",
            "tail-newline": "42 // tail\n",
            "tail-semicolon": "42\n;\n",
            "call-newline": "one()\ntwo()\n42",
            "group-newline": "(1)\n2",
            "comment-separator": "1 /* a\r\n b */ 2",
            "rhs-newline": "1 +\n /* x */ 2",
            "block-in-call": "accept({ 1\n2 },\n 3)",
            "if-else": "if enabled { 1 }\n/*x*/ else if other { 2 } else { 3 }",
            "if-no-else": "if enabled { one() }\n42",
            "loops": "while enabled { if done { break }; continue }\nloop { break 42 }",
            "return-newline": "return\n(42)",
            "return-group": "return (\n42\n)",
            "quoted-name": "`type`(1)",
            "pointer-binding": "var value: ptr<read ptr<mut i32>>=other\nvalue",
            "structural-binding": "let value: (read [u8] from r)? = other\nvalue",
            "structural-cast": "value as ptr<read i32>",
            "comparison-arguments": "call(" + ", ".join(["a < b"] * 256) + ")",
            "generic-call": "factory<i32, Other>(value)",
            "generic-nested-call": "factory<Outer<Inner>>(value)",
            "generic-mixed-comparison": "call(a < b, factory<T>(x))",
            "generic-mixed-nested": "call(a < b, factory<Outer<Inner>>(x))",
            "generic-value": "let convert = parse<i32>\nconvert(value)",
            "generic-semicolon": "factory<T>;\n42",
            "generic-member": "object.convert<T>(value).field",
            "generic-projection-member": "factory<T>.member(value)",
            "generic-drop-member": "factory<T>.drop(value)",
            "contextual-drop-member": "core.mem.drop(value)",
            "generic-compound-types": "factory<[u8; N], ptr<read T>, fn(): U>(value)",
            "generic-constant-comparisons": "factory<{a < b && c > d}>(value)",
            "generic-block-shift": "outer(call<4 + { factory<[i32; 8 >> 1]>(0) }>())",
            "generic-block-boundary-restore": "outer(factory<Buffer<4 + { inner<[i32; 8 >> 1]>(0) } + 2>>())",
            "generic-comment-newline": "let convert = parse<T> /* newline\n */ next()",
            "generic-quirk": "assert(a < b, c > (d))",
            "generic-parenthesized-comparison": "assert((a < b), c > (d))",
            "declaration-generic": "fn identity<T, region r, const N: usize = 4>(read value: T): T { value }",
            "declaration-defaults": "fn defaults<T = i32>(value: T = 42): T { value }",
            "declaration-constraints": "fn convert<T: Trait + ?Sized, U>(value: T): U\nwhere T: Other, U = Result<T> { other(value) }",
            "declaration-public": "internal unsafe const fn identity<T>(value: T): T => value",
            "declaration-parent": "pub parent fn up() { 1 }\ninternal type Node { pub parent: i32 }",
            "declaration-effect": "fn load<T>(value: T): T throws Error where T: Trait { value }",
            "declaration-generic-value": "fn main() => factory<T>",
            "declaration-contextual-format": "fn format(format: format, value: format.Message) { format }",
            "declaration-imports": "pub import dep.api as renamed\nimport core.text.{Text, Other as Alias,}\nimport external.api.*\nfn main() { 42 }",
            "declaration-modules": "pub module tools\n{\nimport dep.api\nmodule child\nfn inspect() { 42 }\nmodule nested { fn inner() { 7 } }\n}\nmodule remote\nfn main() { 0 }",
            "declaration-module-comments": "module one /* a\r\n b */ { import dep\nfn inside() { 1 } }\nmodule two /* c\n d */\nfn main() { 2 }",
            "generic-binding": "var value: Outer<Inner<i32>>=other\nvalue",
        }
        for name, body in accepted.items():
            if not selected(name):
                continue
            path = source("parser-" + name, body if name == "declarations" or name.startswith("declaration-") else "fn main() {\n" + body + "\n}\n")
            reference = run([executable, "syntax", str(path)])
            actual = run([native, "syntax-tree", str(path)])
            data = path.read_bytes()
            nodes, edges, tokens = inspect_native(actual, data)
            wanted = json.loads(reference.stdout)
            lexical = json.loads(run([executable, "tokens", str(path)]).stdout)
            assert tokens == [(token["kind"], token["begin"], token["end"]) for token in lexical["tokens"]], name
            functions = [index for index, node in enumerate(nodes) if node[0] == "function"]
            assert len(functions) == len(wanted["functions"])
            for index, reference_function in zip(functions, wanted["functions"]):
                function = nodes[index]
                identifier = next(nodes[child] for child in edges[function[3]:function[4]] if nodes[child][0] == "name")
                assert data[identifier[1]:identifier[2]].decode().strip('`') == reference_function["name"]
                block = edges[function[4] - 1]
                found = native_shape(block, nodes, edges, tokens, data)
                expected = reference_shape(reference_function["body"])
                assert found == expected, f"{name}: shape differs\n{found}\n{expected}"
            evidence["cases"].append({"name": name, "source_sha256": digest(path), "nodes": len(nodes)})

        rejected = {
            "missing-rhs": "fn main() { 1 + }",
            "visibility-path-removed": "pub(super) fn f() { 0 }",
            "same-line": "fn main() { 1 2 }",
            "comparison-chain": "fn main() { a < b < c }",
            "range-chain": "fn main() { 1..2..3 }",
            "inclusive-bound": "fn main() { 1..= }",
            "let-mut": "fn main() { let mut x = 1 }",
            "missing-initializer": "fn main() { let x }",
            "continue-value": "fn main() { continue 2 }",
            "unclosed-call": "fn main() { call(1 }",
            "unclosed-block": "fn main() { 42",
            "depth": "fn main() { " + "!" * 300 + "true }",
            "depth-block": "fn main() { " + "{" * 300 + "0" + "}" * 300 + " }",
            "depth-else": "fn main() { " + "if true { 0 } else " * 300 + "{ 1 } }",
            "type-unit": "fn inspect(value: ()) { 0 }",
            "type-pointer-access": "fn inspect(value: ptr<i32>) { 0 }",
            "type-pointer-close": "fn inspect(value: ptr<read i32) { 0 }",
            "type-local-owner": "fn inspect(value: local i32) { 0 }",
            "type-array-count": "fn inspect(value: [u8;]) { 0 }",
            "type-array-close": "fn inspect(value: [u8) { 0 }",
            "type-tuple-element": "fn inspect(value: (u8,,i32)) { 0 }",
            "type-empty-sources": "fn inspect(value: read Text from ()) { 0 }",
            "type-source-tail": "fn inspect(value: read Text from (a,)) { 0 }",
            "depth-type-array": "fn inspect(value: " + "[" * 300 + "u8" + "]" * 300 + ") { 0 }",
            "depth-type-owner": "fn inspect(value: " + "heap " * 300 + "u8) { 0 }",
            "generic-missing-type": "fn inspect(value: List<type Item = >) { 0 }",
            "generic-missing-region": "fn inspect(value: View<region>) { 0 }",
            "generic-missing-close": "fn inspect(value: List<T) { 0 }",
            "outcome-bare": "fn inspect(value: Outcome) { 0 }",
            "outcome-quoted-bare": "fn inspect(value: `Outcome`) { 0 }",
            "outcome-arity": "fn inspect(value: Outcome<T>) { 0 }",
            "outcome-extra": "fn inspect(value: Outcome<T, E, U>) { 0 }",
            "outcome-region": "fn inspect(value: Outcome<T, region r>) { 0 }",
            "outcome-associated": "fn inspect(value: Outcome<Item = T, E>) { 0 }",
            "callable-result": "fn inspect(value: fn()) { 0 }",
            "callable-parameter": "fn inspect(value: fn(,): T) { 0 }",
            "callable-abi": "fn inspect(value: extern C fn(): T) { 0 }",
            "callable-effect-type": "fn inspect(value: fn(): T throws ) { 0 }",
            "stored-effect": "fn inspect(value: T throws E) { 0 }",
            "generic-const-no-type": "fn inspect<const N>() { 0 }",
            "generic-region-default": "fn inspect<region r = T>() { 0 }",
            "generic-default-missing": "fn inspect<T = >() { 0 }",
            "generic-declaration-close": "fn inspect<T(value: T) { 0 }",
            "constraint-missing-bound": "fn inspect<T>() where T: { 0 }",
            "parameter-default-missing": "fn inspect(value: T = ) { 0 }",
            "function-arrow-result": "fn inspect() -> T { 0 }",
            "generic-speculation-rollback": "fn main() { a < (b + c) > (d) }",
            "generic-suppressed-newline": "fn main() { (factory<T>\n + other) }",
            "generic-empty-application": "fn main() { factory<>(value) }",
            "generic-after-call": "fn main() { factory<T>() < U > (value) }",
            "pointer-expression-missing-projection": "fn main() { ptr<read i32> }",
            "await-sync-body": "fn inspect() { await work() }",
            "await-sync-closure": "async fn outer() { let inner = fn() { await work() }; await work() }",
            "import-path-missing": "import",
            "import-alias-missing": "import dep as",
            "import-empty-group": "import dep.{}",
            "import-group-comma": "import dep.{A B}",
            "import-group-close": "import dep.{A",
            "import-item-separator": "import dep fn main() { 0 }",
            "module-name-missing": "module {}",
            "module-item-separator": "module dep fn main() { 0 }",
            "module-close": "module dep { fn inside() { 0 }",
            "depth-module": "module nested { " * 300 + "}" * 300,
            "projection-member": "fn inspect(value: T.(Trait).) { 0 }",
            "depth-type-generic": "fn inspect(value: " + "Outer<" * 300 + "T" + ">" * 300 + ") { 0 }",
            "depth-type-callable": "fn inspect(value: " + "fn(): " * 300 + "T) { 0 }",
        }
        for name, text in rejected.items():
            if not selected(name):
                continue
            path = source("parser-" + name, text)
            reference = run([executable, "syntax", str(path)], 1)
            actual = run([native, "syntax-tree", str(path)], 1)
            inspect_native(actual, path.read_bytes())
            wanted = re.search(r":(\d+):(\d+): error\[(\w+)\]: ([^\n]*)", reference.stderr)
            found = re.search(r"error\[(\w+)\] (\d+):(\d+) ([^\n]*)", actual.stderr)
            assert wanted and found, (name, reference.stderr, actual.stderr)
            begin = int(found[2])
            data = path.read_bytes()
            line = data[:begin].count(b"\n") + 1
            column = len(data[data.rfind(b"\n", 0, begin) + 1:begin].decode()) + 1
            assert found[1] == wanted[3], (name, found[0], wanted[0])
            if not name.startswith("depth"):
                assert (str(line), str(column)) == wanted.group(1, 2), (name, found[0], wanted[0])
            if name in {"pointer-expression-missing-projection", "await-sync-body", "await-sync-closure"}:
                assert found[4] == wanted[4], (found[0], wanted[0])
            evidence["cases"].append({"name": name, "phase": found[1], "source_sha256": digest(path)})

        for name, text in {"recovery": "fn main() {\nlet a =\n;\nlet b =\n;\n42\n}\nfn after() { 7 }",
                           "recovery-type": "fn main() {\nlet a: [u8;] = x;\nlet b: ptr<i32> = x;\n42\n}\nfn after() { 7 }",
                           "recovery-generic": "fn main() {\nlet a: List<region> = x;\nlet b: fn(): = x;\n42\n}\nfn after() { 7 }",
                           "recovery-application": "fn main() {\nlet a = factory<type Item = >();\nlet b = (factory<T>\n + other);\n42\n}\nfn after() { 7 }",
                           "recovery-await": "async fn outer() {\nlet broken = fn(,) {};\nawait work();\n42\n}\nfn after() { await work(); 7 }",
                           "recovery-module": "module broken { import dep as; import missing fn inside() { 42 } }\nfn after() { 7 }",
                           "recovery-product": "type Product { one: ; two: }\nfn after() { 42 }"}.items():
            if not selected(name):
                continue
            path = source("parser-" + name, text)
            actual = run([native, "syntax-tree", str(path)], 1)
            nodes, edges, tokens = inspect_native(actual, path.read_bytes())
            assert sum(node[0] == "function" for node in nodes) >= 1, actual.stdout
            assert sum(node[0] == "error" for node in nodes) >= (2 if name.startswith("recovery") else 1), actual.stdout
            if name.startswith("recovery"):
                assert sum(node[0] == "function" for node in nodes) == (1 if name == "recovery-product" else 2)
                assert any(node[0] == "integer" and path.read_bytes()[node[1]:node[2]] == b"42" for node in nodes)
            if name == "recovery-await":
                assert sum(node[0] == "await" for node in nodes) == 1, actual.stdout
                assert actual.stderr.count("`await` is only valid inside an async function body") == 1, actual.stderr
            assert f"error[{'parse' if name.startswith('recovery') else 'feature'}]" in actual.stderr, actual.stderr
            if name.startswith("recovery"):
                reference = run([executable, "syntax", str(path)], 1)
                projected = run([native, "syntax", str(path)], 1)
                assert projected.stdout == reference.stdout, name
                assert "error[parse]" in projected.stderr, projected.stderr
            evidence["cases"].append({"name": name, "source_sha256": digest(path)})

        for name, text in (
            ("syntax-recovery-lexical", "fn keep() { 1 }\n~\n"),
            ("syntax-recovery-await-numbering", "async fn f() { await task() garbage; await other() }\n"),
        ):
            if selected(name):
                path = source(name, text)
                reference = run([executable, "syntax", str(path)], 1)
                actual = run([native, "syntax", str(path)], 1)
                assert actual.stdout == reference.stdout and actual.stderr == reference.stderr, (
                    name, actual.stderr, reference.stderr)
                evidence["cases"].append({"name": name, "source_sha256": digest(path)})

        bad_text = (('"\\q"', "invalid text escape"),
                    ('"\\x80"', "text byte escape requires two hexadecimal digits no greater than 7f"),
                    ('"\\u{}"', "invalid Unicode scalar escape"),
                    ('"\\u{d800}"', "invalid Unicode scalar escape"),
                    ('"\\u{110000}"', "invalid Unicode scalar escape"),
                    ('b"\\u{41}"', "invalid text escape"),
                    ('b"\\xgg"', "byte escape requires two hexadecimal digits"),
                    ('b"\u00e9"', "byte text must contain only ASCII characters"))
        for i, (literal, message) in enumerate(bad_text):
            if not selected(f"text-{i}"):
                continue
            path = source(f"parser-text-{i}", "fn main() { " + literal + " }\n")
            actual = run([native, "syntax-tree", str(path)], 1)
            found = re.search(r"error\[lex\] (\d+):(\d+) ([^\n]*)", actual.stderr)
            assert found and message == found[3], (message, actual.stderr)
            assert path.read_bytes()[int(found[1]):int(found[2])].decode() == literal
            evidence["cases"].append({"name": f"text-{i}", "source_sha256": digest(path)})

        grammar = {
            "products": ("@derive(Clone) copy type Pair<T> { @pinned pub first: T; second: T; init(value: T) { self.first = value }; drop {} ; mut unsafe fn reset(): Unit {} }", {"product": 1, "field-declaration": 2, "constructor": 1, "destructor": 1, "attribute": 2}),
            "contextual-extend": ("fn extend() {} fn inspect() { let extend = callback; extend(items); extend(take items); extend.extend(items); extend + 1; extend<T>(items) }", {"function": 2, "call": 4}),
            "nested-extension": ("fn inspect() { extend<T> Pair<T> { fn method() {} }; extend (Pair<i32>) { fn other() {} } }", {"extension": 2, "function": 3}),
            "extension-lifecycle": ("type Resource {} extend Resource { init(value: i32) {} drop {} }", {"constructor": 1, "destructor": 1, "extension": 1}),
            "const-receiver-methods": ("type Cursor<T> { inner: T }\nextend<T>\n    Cursor<T> { pub static const fn new(take inner: T): Cursor<T> { Cursor(inner) }; pub mut const fn get_mut(): mut T from self { mut self.inner } }", {"extension": 1, "function": 2, "modifier": 4}),
            "union": ("union Bits<T> { integer: u32, other: T }", {"union": 1, "field-declaration": 2}),
            "enum": ("copy enum Event<T> { Empty, Value(T), Record { value: T }, Code = 4 }", {"enumeration": 1, "variant-declaration": 4, "members": 1}),
            "interface": ("unsafe interface Source<T>: Base { type Item<U>: Bound where U: Copy = List<U>; const COUNT: usize = 2; fn next(): T\nasync(heap) mut fn total(): i32\nfn defaulted(): T { other() } }", {"interface": 1, "associated-type": 1, "constant": 1, "function": 3}),
            "extension": ("unsafe extend<T> Pair<T> implements Source<T> where T: Copy { type Item = T; const COUNT: usize = 2; static unsafe fn empty(): Unit {} }\nextend Pair<i32> not Send", {"extension": 1, "negative-extension": 1, "associated-type": 1}),
            "values": ("alias Names<T> = List<T>\nconst COUNT: usize = 4\nstatic mut TOTAL: i32 = 0", {"alias": 1, "constant": 1, "static": 1}),
            "foreign": ('extern "C" { unsafe fn call(value: i32, ...): i32; static mut COUNT: i32 }\nextern "C" fn exported(value: i32, args: ...): i32 { value }', {"foreign": 2, "function": 2, "type-variadic": 2}),
            "macros": ("macro select { ($value:expr) => { nested!([$value]) }; }\nselect!{ item }\nfn apply() { let callback: api.selector!(r) = take fn(value) { value }; callback(1) }", {"macro-definition": 1, "macro-invocation": 2, "closure": 1}),
            "patterns": ("fn inspect((a, b): (i32, i32)) { let [first, rest @ ..] = values; let Pair { first: value, .. } = pair; let present(found) = optional else { return }; match take found { -3..=0 | 2 => 1, Event.Value(x) if x > 0 => x, _ => 0 } }", {"pattern-tuple": 1, "pattern-array": 1, "pattern-at": 1, "pattern-product": 1, "let-else": 1, "match": 1, "arm": 3, "guard": 1, "pattern-range": 1, "pattern-or": 1}),
            "conditions": ("fn inspect() { if let present(x) = value, x > 0 { x } else { 0 }; while let success(x) = next(), x > 0 { break }; label outer: for (a, b) in pairs { if a { continue label outer }; break label outer b } }", {"conditions": 2, "condition": 2, "for": 1, "label": 3}),
            "closures": ("fn inspect() { (async take fn(read x: T): T throws Error => x, fn((a, b)) { a }, async { await work() }) }", {"closure": 3, "await": 1, "type-effect": 1}),
            "postfix": ("fn inspect() { call(value: 1, other: 2); object?.field; T.(Trait).member; [T; 4].(Trait).member }", {"named-argument": 2, "optional-field": 1, "projection": 1, "type-projection": 1, "type-array": 1}),
            "errors-owners": ("fn inspect() { unsafe { (try call(), capture other(), none, present(1), success(2), failure(3), heap value, shared value, local shared value, weak owner, pinned heap value) }; throw error }", {"unsafe": 1, "try": 1, "capture": 1, "none": 1, "present": 1, "success": 1, "failure": 1, "owner": 5, "throw": 1}),
            "interpolation": ('fn inspect() { f"head {{literal}} {call(1)} middle {f"nested {value}"} tail" }', {"interpolation": 2, "format-hole": 3}),
            "async-callable": ("fn inspect(value: async fn(): i32) {}", {"type-callable": 1, "type-modifier": 1}),
            "callable-bound": ("fn inspect(value: any for<region r> fn(read T from r): Unit) {}", {"type-erased": 1, "type-callable": 1, "type-binders": 1}),
            "nested-items": ("fn inspect() { type Local {} fn inner() {} const VALUE: i32 = 2; inner() }", {"product": 1, "function": 2, "constant": 1}),
            "signature-newline": ("interface Source { fn first(): i32\nfn second():\n i32\n}\nfn inspect():\nmut [i32; 4] from values {}", {"interface": 1, "function": 3}),
            "grouped-projection": ("fn inspect() { (read T from r).(Trait).member; ([T; N]).(Trait).member }", {"type-projection": 2, "type-group": 2, "type-borrow": 1}),
            "pointer-projection": ("fn inspect() { ptr<read i32>.(Trait).member(); ptr<mut ptr<read i32>>.(Trait).member; ptr < other }", {"type-projection": 2, "type-pointer": 3, "call": 1, "binary": 1}),
            "header-range": ("fn inspect() { match 1.. { _ => 0 }; for x in 1.. {} }", {"match": 1, "for": 1, "range": 2}),
            "nested-async": ("fn inspect() { async fn inner() { await work() }; async fn(x) => await x }", {"function": 2, "closure": 1, "await": 2}),
            "sources-path": ("fn inspect(value: read T from package.region_name) {}", {"type-sources": 1}),
            "contextual-copy": ("fn inspect() { core.ptr.copy(a, b, n) }", {"field": 2}),
        }
        for name, (text, required) in grammar.items():
            if not selected("grammar-" + name):
                continue
            path = source("parser-grammar-" + name, text)
            actual = run([native, "syntax-tree", str(path)])
            if name in ("pointer-projection", "const-receiver-methods"):
                run([executable, "syntax", str(path)])
            data = path.read_bytes()
            nodes, edges, tokens = inspect_native(actual, data)
            lexical = json.loads(run([executable, "tokens", str(path)]).stdout)
            assert tokens == [(token["kind"], token["begin"], token["end"]) for token in lexical["tokens"]], name
            for kind, count in required.items():
                assert sum(node[0] == kind for node in nodes) == count, (name, kind, count, actual.stdout)
            evidence["cases"].append({"name": "grammar-" + name, "source_sha256": digest(path), "nodes": len(nodes)})

        invalid_grammar = {
            "union-method": "union Bad { fn method() {} }",
            "optional-index": "fn bad() { value?.0 }",
            "optional-projection": "fn bad() { T?.(Trait).member }",
            "standalone-rest": "fn bad() { let .. = value }",
            "tuple-rest": "fn bad() { let (a, ..) = value }",
            "pinned-constructor": "fn bad() { pinned value }",
            "callable-varargs": "fn bad(value: fn(i32, ...): Unit) {}",
            "callable-empty-varargs": 'fn bad(value: extern "C" fn(...): Unit) {}',
            "pattern-escape": r'fn bad() { match value { "\q" => 0 } }',
            "foreign-body": 'extern "C" { fn bad(): Unit {} }',
            "foreign-default": 'extern "C" { fn bad(value: i32 = 0): Unit; }',
            "foreign-pattern": 'extern "C" { fn bad((a, b): (i32, i32)): Unit; }',
            "foreign-varargs": 'extern "C" { fn bad(...): Unit; }',
            "native-varargs": "fn bad(value: i32, ...): Unit {}",
            "native-cursor": "fn bad(value: i32, args: ...): Unit {}",
            "foreign-item": 'extern "C" { type Bad {} }',
            "interface-result": "interface Bad { fn method(); }",
            "duplicate-rest": "fn bad() { let [.., ..] = values }",
            "rest-tail": "fn bad() { let Pair { .., value } = pair }",
            "pattern-range": "fn bad() { match value { 1..other => 0 } }",
            "condition-tail": "fn bad() { if true, {} }",
            "arm-arrow": "fn bad() { match value { _ 0 } }",
            "named-order": "fn bad() { call(value: 1, 2) }",
            "token-tree": "macro bad { ([)] }",
            "macro-close": "fn bad() { call!([) }",
            "constructor-body": "type Bad { init() => 1 }",
            "constructor-file": "init() {}",
            "destructor-file": "drop {}",
            "interpolation-escape": r'fn bad() { f"bad \q {value}" }',
            "depth-pattern": "fn bad() { let " + "[" * 300 + "x" + "]" * 300 + " = values }",
            "depth-macro": "macro bad { " + "(" * 300 + ")" * 300 + " }",
        }
        for name, text in invalid_grammar.items():
            if not selected("grammar-invalid-" + name):
                continue
            path = source("parser-grammar-invalid-" + name, text)
            actual = run([native, "syntax-tree", str(path)], 1)
            inspect_native(actual, path.read_bytes())
            phase = "limit" if name.startswith("depth-") else "lex" if name in {"interpolation-escape", "pattern-escape"} else "parse"
            assert "error[" + phase + "]" in actual.stderr, (name, actual.stderr)
            evidence["cases"].append({"name": "grammar-invalid-" + name, "source_sha256": digest(path), "phase": phase})

        if selected("import-dotted-group"):
            path = source("parser-import-dotted-group", "import dep.{nested.Name}")
            actual = run([native, "syntax-tree", str(path)], 1)
            assert "error[parse]" in actual.stderr, actual.stderr
            evidence["cases"].append({"name": "import-dotted-group", "source_sha256": digest(path)})

        for name, text, expected in (("empty-module", "", 0),
                                      ("parser-budget", "fn main() {\n" + "let x =;\n" * 140 + "}\n", 1),
                                      ("speculation-budget", "fn main() {\n" + "let x = f<(a + b)>(c);\n" * 140 + "}\n", 1)):
            if not selected(name):
                continue
            path = source("parser-" + name, text)
            reference = run([executable, "syntax", str(path)], expected)
            actual = run([native, "syntax-tree", str(path)], expected)
            inspect_native(actual, path.read_bytes())
            if expected:
                assert actual.stderr.count("error[parse]") == reference.stderr.count("error[parse]") == 140
            evidence["cases"].append({"name": name, "source_sha256": digest(path)})

        def type_shape(index, nodes, edges, tokens, data):
            kind, begin, end, first, last, operation, _ = nodes[index]
            children = edges[first:last]
            if kind == "default-value":
                assert len(children) == 1 and not nodes[children[0]][0].startswith("type"), (kind, children)
                expression = nodes[children[0]]
                return "default-value(expr[" + data[expression[1]:expression[2]].decode() + "])"
            if kind == "name":
                return data[begin:end].decode().strip('`')
            if kind == "type":
                if all(nodes[child][0] == "name" for child in children):
                    return ".".join(type_shape(child, nodes, edges, tokens, data) for child in children)
                assert len(children) == 1, (kind, children)
                return type_shape(children[0], nodes, edges, tokens, data)
            structural = {"generic-apply", "generic-parameters", "generic-parameter", "bounds", "constraints", "constraint", "default-type", "default-value", "visibility", "modifier", "parameters", "parameter", "module", "module-declaration", "module-body", "import", "import-path", "import-alias", "import-group", "import-name", "import-glob", "function", "block"}
            if not kind.startswith("type-") and kind not in structural:
                return "expr[" + data[begin:end].decode() + "]"
            label = kind.removeprefix("type-")
            if kind in {"type-owner", "type-pointer", "type-borrow", "type-modifier", "type-parameter", "generic-parameter", "constraint", "modifier", "parameter"} and operation != -1:
                token = tokens[operation]
                qualifier = data[token[1]:token[2]].decode()
                if kind == "type-owner" and qualifier == "local":
                    qualifier = " ".join(data[begin:end].decode().split()[:2])
                label += "[" + qualifier + "]"
            return label + "(" + ",".join(type_shape(child, nodes, edges, tokens, data) for child in children) + ")"

        structural_types = {
            "qualified": ("core.text.Text", "core.text.Text"),
            "inferred": ("_", "_"),
            "slice": ("[u8]", "slice(u8)"),
            "array": ("[i32; 2 + 3]", "array(i32,expr[2 + 3])"),
            "nested-array": ("[[u8; 4]; 2]", "array(array(u8,expr[4]),expr[2])"),
            "group": ("(i32)", "group(i32)"),
            "tuple": ("(i32, [u8],)", "tuple(i32,slice(u8))"),
            "single-tuple": ("(i32,)", "tuple(i32)"),
            "borrow": ("read [u8] from r", "sources(borrow[read](slice(u8)),r)"),
            "mutable": ("mut i32 from static", "sources(borrow[mut](i32),static)"),
            "sources": ("read Text from (a, static, b)", "sources(borrow[read](Text),a,static,b)"),
            "borrow-optional": ("read i32? from r", "sources(borrow[read](optional(i32)),r)"),
            "optional-borrow": ("(read i32 from r)?", "optional(group(sources(borrow[read](i32),r)))"),
            "double-optional": ("i32??", "optional(optional(i32))"),
            "heap": ("heap [u8]", "owner[heap](slice(u8))"),
            "shared": ("shared Item", "owner[shared](Item)"),
            "weak": ("weak Item", "owner[weak](Item)"),
            "local-shared": ("local shared Item", "owner[local shared](Item)"),
            "local-weak": ("local weak Item", "owner[local weak](Item)"),
            "pinned": ("pinned heap Item", "pinned(owner[heap](Item))"),
            "pinned-view": ("pinned read Item from r", "pinned(sources(borrow[read](Item),r))"),
            "pointer": ("ptr<read i32>", "pointer[read](i32)"),
            "nested-pointer": ("ptr<read ptr<mut i32>>", "pointer[read](pointer[mut](i32))"),
            "pointer-optional": ("ptr<mut i32>?", "optional(pointer[mut](i32))"),
            "multiline": ("[\n(read Text from (\na, b\n), u8)\n]", "slice(tuple(sources(borrow[read](Text),a,b),u8))"),
            "generic": ("List<u8>", "apply(List,arguments(argument(u8)))"),
            "generic-nested": ("Outer<Inner<i32>>", "apply(Outer,arguments(argument(apply(Inner,arguments(argument(i32))))))"),
            "generic-region": ("View<region r, region static, T,>", "apply(View,arguments(region-argument(r),region-argument(static),argument(T)))"),
            "generic-const": ("Buffer<4, true, b'x'>", "apply(Buffer,arguments(const-argument(expr[4]),const-argument(expr[true]),const-argument(expr[b'x'])))"),
            "generic-const-name": ("Buffer<N + 1>", "apply(Buffer,arguments(const-argument(expr[N + 1])))"),
            "generic-const-nested": ("Outer<Buffer<4>>", "apply(Outer,arguments(argument(apply(Buffer,arguments(const-argument(expr[4]))))))"),
            "generic-const-shift": ("Buffer<{N >> 1}>", "apply(Buffer,arguments(const-argument(expr[N >> 1])))"),
            "generic-explicit-const": ("Buffer<const {N + 1}>", "apply(Buffer,arguments(const-argument(expr[N + 1])))"),
            "generic-associated": ("Future<Output = i32>", "apply(Future,arguments(argument(Output,i32)))"),
            "generic-explicit-associated": ("Future<type Output = i32>", "apply(Future,arguments(argument(Output,i32)))"),
            "generic-associated-const": ("Buffer<const N = 2 + 3>", "apply(Buffer,arguments(const-argument(N,expr[2 + 3])))"),
            "outcome": ("Outcome<T, Error>", "outcome(Outcome,arguments(argument(T),argument(Error)))"),
            "outcome-quoted": ("`Outcome`<T, Error>", "outcome(Outcome,arguments(argument(T),argument(Error)))"),
            "erased": ("any Trait + Other<T>", "erased(Trait,apply(Other,arguments(argument(T))))"),
            "opaque": ("some Trait<Item = T>", "opaque(apply(Trait,arguments(argument(Item,T))))"),
            "ranked-bound": ("any for<region r> Trait<region r>", "erased(for(binders(r),apply(Trait,arguments(region-argument(r)))))"),
            "projection": ("T.(Trait).Item", "projection(T,Trait,Item)"),
            "slice-projection": ("[u8].(Trait).Item", "projection(slice(u8),Trait,Item)"),
            "generic-projection": ("Container<T>.(Trait<U>).Item<V>", "projection(apply(Container,arguments(argument(T))),apply(Trait,arguments(argument(U))),Item,arguments(argument(V)))"),
            "chained-projection": ("T.(Trait).Item.(Other).Value?", "optional(projection(projection(T,Trait,Item),Other,Value))"),
            "callable": ("fn(): Unit", "callable(parameters(),Unit)"),
            "callable-modes": ("mut fn(read i32, take T,): bool", "callable(modifier[mut](),parameters(parameter[read](i32),parameter[take](T)),bool)"),
            "callable-consuming": ("take fn(T): U", "callable(modifier[take](),parameters(parameter(T)),U)"),
            "callable-foreign": ('unsafe extern "C" fn(ptr<read u8>, ...): i32', 'callable(modifier[unsafe](),modifier[extern](expr["C"]),parameters(parameter(pointer[read](u8)),variadic()),i32)'),
            "callable-effect": ("fn(T): U throws Error", "callable(parameters(parameter(T)),U,effect(Error))"),
            "callable-ranked": ("for<region r> fn(read Text from r): read Text from r", "callable(binders(r),parameters(parameter[read](sources(Text,r))),sources(borrow[read](Text),r))"),
            "callable-nested-effect": ("fn(): fn(): T throws Error", "callable(parameters(),callable(parameters(),T,effect(Error)))"),
            "callable-grouped-effect": ("fn(): (fn(): T) throws Error", "callable(parameters(),group(callable(parameters(),T)),effect(Error))"),
        }
        for name, (text, expected) in structural_types.items():
            if not selected("type-" + name):
                continue
            path = source("parser-type-" + name, f"fn inspect(value: {text}): {text} {{ 0 }}\n")
            if name != "generic-explicit-const":
                run([executable, "syntax", str(path)])
            reference = run([executable, "tokens", str(path)])
            actual = run([native, "syntax-tree", str(path)])
            data = path.read_bytes()
            nodes, edges, tokens = inspect_native(actual, data)
            assert tokens == [(token["kind"], token["begin"], token["end"]) for token in json.loads(reference.stdout)["tokens"]], name
            function = nodes[-2]
            assert function[0] == "function", function
            children = edges[function[3]:function[4]]
            parameter = edges[nodes[children[1]][3]]
            annotation = edges[nodes[parameter][4] - 1]
            for index in (annotation, children[2]):
                found = type_shape(index, nodes, edges, tokens, data)
                assert found == expected, (name, found, expected)
            if name == "double-optional":
                assert [data[node[1]:node[2]].decode() for node in nodes if node[0] == "type-optional"] == ["i32?", "i32??"] * 2
            evidence["cases"].append({"name": "type-" + name, "source_sha256": digest(path)})

        signatures = {
            "full": (
                "internal unsafe const fn select<region r: static, T: Trait + ?Sized = Other, const N: usize = 4>(read value: T = input): T throws Error\nwhere T: Other + ?Sized, region r: static, T = Result<T> => value",
                ["visibility()", "modifier[unsafe]()", "modifier[const]()", "select",
                 "generic-parameters(generic-parameter[region](r,bounds(static)),generic-parameter(T,bounds(Trait,modifier[?](Sized)),default-type(Other)),generic-parameter[const](N,usize,default-value(expr[4])))",
                 "parameters(parameter[read](value,T,default-value(expr[input])))", "T", "effect(Error)",
                 "constraints(constraint[:](T,bounds(Other,modifier[?](Sized))),constraint[:](modifier[region](r),bounds(static)),constraint[=](T,apply(Result,arguments(argument(T)))))"]),
            "callable-bound": (
                "fn invoke<F: for<region r> fn(read Text from r): Unit>(take operation: F): Unit { operation(value) }",
                ["invoke", "generic-parameters(generic-parameter(F,bounds(callable(binders(r),parameters(parameter[read](sources(Text,r))),Unit))))", "parameters(parameter[take](operation,F))", "Unit"]),
            "outer-effect": (
                "fn make(): (fn(): T) throws Error => factory<T>",
                ["make", "parameters()", "group(callable(parameters(),T))", "effect(Error)"]),
            "inner-effect": (
                "fn make(): fn(): T throws Error => factory<T>",
                ["make", "parameters()", "callable(parameters(),T,effect(Error))"]),
            "format-parameters": (
                "fn inspect(value: format core.fmt.Message, other: format Message) { 0 }",
                ["inspect", "parameters(parameter(value,modifier[format](),core.fmt.Message),parameter(other,modifier[format](),Message))"]),
        }
        for name, (text, expected) in signatures.items():
            if not selected("signature-" + name):
                continue
            path = source("parser-signature-" + name, text)
            run([executable, "syntax", str(path)])
            actual = run([native, "syntax-tree", str(path)])
            data = path.read_bytes()
            nodes, edges, tokens = inspect_native(actual, data)
            function = nodes[-2]
            children = edges[function[3]:function[4] - 1]
            found = [type_shape(child, nodes, edges, tokens, data) for child in children]
            assert found == expected, (name, found, expected)
            evidence["cases"].append({"name": "signature-" + name, "source_sha256": digest(path)})

        if selected("application-structure"):
            path = source("parser-generic-application-structure", "fn main() { factory<[u8], region r, const N = 4>(value) }")
            run([executable, "syntax", str(path)])
            actual = run([native, "syntax-tree", str(path)])
            data = path.read_bytes()
            nodes, edges, tokens = inspect_native(actual, data)
            applications = [index for index, node in enumerate(nodes) if node[0] == "generic-apply"]
            assert len(applications) == 1, applications
            found = type_shape(applications[0], nodes, edges, tokens, data)
            assert found == "generic-apply(factory,arguments(argument(slice(u8)),region-argument(r),const-argument(N,expr[4])))", found
            evidence["cases"].append({"name": "application-structure", "source_sha256": digest(path)})

        module_cases = {
            "imports": (
                "internal import dep.api as selected;\nimport dep.{A, B as C,}\nimport dep.*",
                "module(import(visibility(),import-path(dep,api),import-alias(selected)),import(import-path(dep),import-group(import-name(A),import-name(B,import-alias(C)))),import(import-path(dep),import-glob()))",
                ["internal import dep.api as selected"]),
            "inline": (
                "pub module api {\nimport dep\nmodule child;\nfn entry() { 42 }\n}",
                "module(module-declaration(visibility(),api,module-body(import(import-path(dep)),module-declaration(child),function(entry,parameters(),block(expr[42])))))",
                ["module child"]),
            "external-and-nested": (
                "module one\n{\nmodule two {}\n}\nmodule three\nfn after() { 0 }",
                "module(module-declaration(one,module-body(module-declaration(two,module-body()))),module-declaration(three),function(after,parameters(),block(expr[0])))",
                []),
            "quoted": (
                "import `type`.`module`.{`fn` as escaped,}\nmodule `type`;",
                "module(import(import-path(type,module),import-group(import-name(fn,import-alias(escaped)))),module-declaration(type))",
                ["module `type`"]),
            "comment-lookahead": (
                "module outer /* c\n */ { import dep }\nmodule remote /* c\n */\nfn after() { 0 }",
                "module(module-declaration(outer,module-body(import(import-path(dep)))),module-declaration(remote),function(after,parameters(),block(expr[0])))",
                []),
        }
        for name, (text, expected, terminated) in module_cases.items():
            if not selected("module-" + name):
                continue
            path = source("parser-module-" + name, text)
            run([executable, "syntax", str(path)])
            reference = run([executable, "tokens", str(path)])
            actual = run([native, "syntax-tree", str(path)])
            data = path.read_bytes()
            nodes, edges, tokens = inspect_native(actual, data)
            assert tokens == [(token["kind"], token["begin"], token["end"]) for token in json.loads(reference.stdout)["tokens"]], name
            found = type_shape(len(nodes) - 1, nodes, edges, tokens, data)
            assert found == expected, (name, found, expected)
            marked = [data[node[1]:node[2]].decode() for node in nodes if node[0] in {"import", "module-declaration"} and node[6]]
            assert sorted(marked) == sorted(terminated), (name, marked, terminated)
            if name == "comment-lookahead":
                assert any(node[0] == "module-declaration" and data[node[1]:node[2]] == b"module remote" for node in nodes)
            evidence["cases"].append({"name": "module-" + name, "source_sha256": digest(path)})
        if selected("syntax-inspection-json"):
            for name, text in (
                ("empty", ""),
                ("mixed", 'copy type P { value: ptr<read i32> }\nalias A = x.Y<i32>\n'
                 'fn f() { var x: i32; x += 1 as i32; thing<T>.member<U>(arg: x); x .. }\n'
                 'fn text() { "escape: \\\\ \\" \\t"; "é" }\n'),
                ("branches", "fn f() { if a, b { match x { -3..=0 | 2 if ready => y as i32, _ => 0 } } "
                 "else { label outer: while check(), y as bool { break label outer } } }\n"),
                ("closures", "fn f() { take fn(x: i32) => x as i64; async { await a() }; "
                 "async take fn() throws E { await b() } }\n"),
                ("async-comparison", "async fn f() { a < { await work() } + c }\n"),
            ):
                path = source("syntax-inspection-" + name, text)
                reference = run([executable, "syntax", str(path)])
                actual = run([native, "syntax", str(path)])
                assert actual.stdout == reference.stdout and not actual.stderr, name
            evidence["cases"].append({"name": "syntax-inspection-json"})
        if selected("package-entry-syntax"):
            import shutil

            fixture = directory / "path-dependency"
            shutil.copytree(ROOT / "packages" / "path-dependency", fixture, dirs_exist_ok=True)
            package = fixture / "app"
            manifest = package / "package.mettle"
            entry = package / "src" / "main.mt"
            lock = package / "lock.mettle"
            entry.write_text("fn main() { await work() }\n")
            reference = run([executable, "check", str(package)], 1)
            expected_lock = lock.read_bytes()
            lock.unlink()
            locked = run([native, "check", str(package), "--locked"], 1)
            assert "error[lock]" in locked.stderr and not lock.exists(), locked.stderr
            actual = run([native, "check", str(manifest), "--entry", "main"], 1)
            assert actual.stderr == reference.stderr and not actual.stdout, actual.stderr
            assert lock.read_bytes() == expected_lock, "native check generated a different lock"
            frozen = run([native, "check", str(package), "--frozen"], 1)
            assert frozen.stderr == reference.stderr and lock.read_bytes() == expected_lock, frozen.stderr
            (fixture / "units" / "package.mettle").unlink()
            actual = run([native, "check", str(package)], 1)
            assert "units/package.mettle" in actual.stderr and "error[" in actual.stderr, actual.stderr
            evidence["cases"].append({"name": "package-entry-syntax"})
        if selected("package-scalar-check"):
            import shutil

            fixture = directory / "scalar-path-dependency"
            shutil.copytree(ROOT / "packages" / "path-dependency", fixture, dirs_exist_ok=True)
            app = fixture / "app"
            math = fixture / "mathlib"
            external = math / "src" / "twice.mt"
            for package in (app, math):
                run([executable, "check", str(package)])
                actual = run([native, "check", str(package), "--locked"])
                assert not actual.stdout and not actual.stderr, actual.stderr
            original = external.read_text()
            nested = external.parent / "twice"
            nested.mkdir(exist_ok=True)
            (nested / "module.mt").write_text(original)
            for tool in (executable, native):
                actual = run([tool, "check", str(app)], 1)
                assert "error[name]" in actual.stderr and "external module" in actual.stderr, actual.stderr
            external.unlink()
            for tool in (executable, native):
                run([tool, "check", str(app)])
            for definition, phase, origin in (
                ("fn double(x: i32): i32 { x * 2 }", "name", math / "src" / "main.mt"),
                ("pub fn double(x: i32): i32 { true }", "type", nested / "module.mt"),
            ):
                (nested / "module.mt").write_text(definition)
                for tool in (executable, native):
                    actual = run([tool, "check", str(app)], 1)
                    assert f"error[{phase}]" in actual.stderr and str(origin) in actual.stderr, actual.stderr
            evidence["cases"].append({"name": "package-scalar-check"})
        llvm = Path(os.environ.get("LLVM_BIN", ROOT.parent / ".tools" / "linux-x86_64" / "llvm" / "bin"))
        runtime = os.environ.get("METTLE_RUNTIME", str(Path(executable).parent / "libmettle_runtime.a"))
        llvm_env = {"PATH": os.pathsep.join((str(llvm), os.environ.get("PATH", ""))),
                    "METTLE_RUNTIME": runtime}
        if selected("package-file-module-visibility"):
            import shutil

            fixture = directory / "file-module-visibility"
            shutil.copytree(ROOT / "packages" / "path-dependency", fixture, dirs_exist_ok=True)
            app = fixture / "app"
            entry = app / "src" / "main.mt"
            math = fixture / "mathlib" / "src"
            outer = math / "twice.mt"
            inner = math / "twice" / "inner"
            inner.mkdir(parents=True, exist_ok=True)
            (inner / "module.mt").write_text(
                "pub fn double(x: i32): i32 { super.hidden.scale(x) }\n")
            hidden = inner.parent / "hidden.mt"
            hidden.write_text("pub parent fn scale(x: i32): i32 { super.times_two(x) }\n")
            (math / "main.mt").write_text(
                '@cfg(true)\npub module twice;\n@cfg(false)\npub module missing;\n'
                'pub module sibling;\n')
            sibling = math / "sibling.mt"
            sibling.write_text("pub fn constant(): i32 { 0 }\n")
            declarations = "pub module inner;\nmodule hidden;\ninternal fn times_two(x: i32): i32 { x * 2 }\n"
            outer.write_text(declarations)
            entry.write_text("fn main(): i32 { mathlib.twice.inner.double(21) }\n")
            output = directory / "file-module-program"
            for tool in (executable, native):
                run([tool, "check", str(app)])
                run([tool, "build", str(app), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)

            def reject(origin, location, message, tools=(executable, native), phase="name"):
                for tool in tools:
                    result = run([tool, "check", str(app)], 1)
                    line = next((line for line in result.stderr.splitlines()
                                 if f"{origin}:{location}: error[{phase}]" in line), "")
                    assert re.search(message, line), result.stderr

            entry.write_text("fn main(): i32 { mathlib.twice.times_two(21) }\n")
            reject(entry, "1:18", r"inaccessible function|function is private|unresolved value")
            entry.write_text("fn main(): i32 { mathlib.twice.hidden.scale(21) }\n")
            private = r"module is private|unresolved value '(mathlib|super)\.twice\.hidden'"
            reject(entry, "1:18", private)
            entry.write_text("fn main(): i32 { mathlib.sibling.constant() }\n")
            sibling.write_text("pub fn constant(): i32 { super.twice.hidden.scale(21) }\n")
            reject(sibling, "1:26", private)
            sibling.write_text("pub fn constant(): i32 { 0 }\n")
            outer.write_text("pub module inner;\nmodule inner;\nmodule hidden;\n")
            reject(outer, "2:1", "duplicate module|more than one module identity")
            outer.write_text("pub module inner;\nmodule hidden;\nmodule alias_path;\n")
            (inner.parent / "alias_path.mt").symlink_to(hidden.name)
            reject(outer, "3:1", "more than one module identity")
            outer.write_text(declarations)
            standalone = math / "standalone.mt"
            standalone.write_text("module twice;\nfn main(): i32 { self.twice.inner.double(21) }\n")
            for tool in (executable, native):
                run([tool, "check", str(standalone)])
                run([tool, "build", str(standalone), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            for declaration in ("pub import mathlib.twice.*", "import mathlib.twice.*"):
                entry.write_text(f"{declaration}\nfn main(): i32 {{ 0 }}\n")
                reject(entry, "1:1", "does not support", (native,), "feature")
            evidence["cases"].append({"name": "package-file-module-visibility"})
        if selected("package-scalar-imports"):
            import shutil

            fixture = directory / "scalar-imports"
            shutil.copytree(ROOT / "packages" / "path-dependency", fixture, dirs_exist_ok=True)
            app = fixture / "app"
            entry = app / "src" / "main.mt"
            math = fixture / "mathlib" / "src"
            (math / "main.mt").write_text(
                "import units;\npub module twice;\n"
                "import twice.double as private_alias;\n"
                "pub fn answer(): i32 { private_alias(units.base()) }\n")
            (math / "twice.mt").write_text(
                "pub fn double(x: i32): i32 { x * 2 }\nfn hidden(): i32 { 0 }\n")
            imports = ("import mathlib as numbers;\n"
                       "import mathlib.{twice as metric, answer as metric, answer as metric};\n"
                       "import mathlib.twice.double as direct;\n")
            entry.write_text(imports +
                             "fn imported(flag: bool): i32 { direct(if flag { return 28 } else { 14 }) }\n"
                             "fn main(): i32 { if imported(true) != 28 { return 0 }; "
                             "numbers.answer() + metric() + metric.double(7) + imported(false) - 84 }\n")
            output = directory / "scalar-import-program"
            for tool in (executable, native):
                run([tool, "check", str(app)])
                run([tool, "build", str(app), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)

            for text, location, phase, message in (
                ("import mathlib.answer as choose;\nimport mathlib.twice.double as choose;\nfn main(): i32 { 0 }",
                 "2:1", "name", r"duplicate explicit (import )?binding"),
                ("import mathlib.answer as choose;\nfn choose(): i32 { 0 }\nfn main(): i32 { choose() }",
                 "1:1", "name", r"duplicate explicit (import )?binding"),
                ("import mathlib.twice.hidden as steal;\nfn main(): i32 { 0 }",
                 "1:1", "name", r"unresolved.*import"),
                ("fn main(): i32 { mathlib.private_alias(21) }",
                 "1:18", "name", r"inaccessible function|import is private"),
                (imports + "fn main(): i32 { let metric = 0; metric() }",
                 "4:34", "type", "expression is not callable"),
            ):
                entry.write_text(text + "\n")
                for tool in (executable, native):
                    result = run([tool, "check", str(app)], 1)
                    line = next((line for line in result.stderr.splitlines()
                                 if f"{entry}:{location}: error[{phase}]" in line), "")
                    assert re.search(message, line), result.stderr
            entry.write_text("import std.{fs};\nfn main(): i32 { 0 }\n")
            actual = run([native, "check", str(app)], 1)
            assert f"{entry}:1:8: error[feature]" in actual.stderr and "has not mounted" in actual.stderr, actual.stderr
            entry.write_text("import mathlib.{Widget as Imported};\n"
                             "copy type Wrapper { imported: Imported; qualified: mathlib.Widget }\n"
                             "fn main(): i32 { 0 }\n")
            for visibility, status in (("pub ", 0), ("", 1)):
                (math / "main.mt").write_text(f"{visibility}copy type Widget {{ value: u64 }}\n")
                for tool in (executable, native):
                    result = run([tool, "check", str(app)], status)
                    if status:
                        assert "error[name]" in result.stderr, result.stderr
            evidence["cases"].append({"name": "package-scalar-imports"})
        if selected("package-scalar-reexports"):
            library = directory / "reexport-library"
            for root in ("core", "std"):
                (library / root).mkdir(parents=True, exist_ok=True)
            (library / "core" / "module.mt").write_text(
                "pub module values;\npub fn answer(): i32 { values.answer() }\n")
            (library / "core" / "values.mt").write_text("pub fn answer(): i32 { 42 }\n")
            root = library / "std" / "module.mt"
            root.write_text("module facade;\npub import facade.{value, values};\n"
                            "pub import core.answer as direct;\n"
                            "import direct as private_alias;\npub import private_alias as promoted;\n"
                            "pub import values.answer as chained;\n")
            facade = root.with_name("facade.mt")
            facade.write_text("pub import core.{answer as value, values};\n")
            entry = source("package-scalar-reexports",
                           "import std.{value as chosen, values as numbers};\n"
                           "fn main(): i32 { chosen() + numbers.answer() + std.direct() + std.promoted() + std.chained() - 168 }\n")
            options = ["--library-dir", str(library)]
            output = directory / "scalar-reexport-program"
            for tool in (executable, native):
                run([tool, "check", str(entry), *options])
                run([tool, "build", str(entry), "-o", str(output), *options], env=llvm_env)
                run([str(output)], 42)

            root.write_text("pub import core.answer as item;\nimport core.values as item;\n")
            entry.write_text("fn main(): i32 { std.item() }\n")
            for tool in (executable, native):
                run([tool, "check", str(entry), *options])
            entry.write_text("import std.item.answer;\nfn main(): i32 { std.item() }\n")
            for tool in (executable, native):
                result = run([tool, "check", str(entry), *options], 1)
                assert f"{entry}:1:1: error[name]: unresolved" in result.stderr, result.stderr

            for text in ("fn hidden(): i32 { 0 }\npub import hidden as leaking;\n",
                         "module facade;\npub import facade as leaking;\n"):
                root.write_text(text + "pub fn value(): i32 { 42 }\n")
                entry.write_text("fn main(): i32 { std.value() }\n")
                for tool in (executable, native):
                    result = run([tool, "check", str(entry), *options], 1)
                    assert f"{root}:2:5: error[name]" in result.stderr or (
                        f"{root}:2:1: error[name]" in result.stderr), result.stderr
                    assert "cannot reexport private or restricted item" in result.stderr, result.stderr
            root.write_text("pub import second as first;\npub import first as second;\n")
            for tool in (executable, native):
                result = run([tool, "check", str(entry), *options], 1)
                assert re.search(rf"{re.escape(str(root))}:1:(1|5): error\[name\]: unresolved.*import", result.stderr), result.stderr
            root.write_text("pub import core.answer as value;\npub import core.answer as value;\n")
            for tool in (executable, native):
                result = run([tool, "check", str(entry), *options], 1)
                assert re.search(rf"{re.escape(str(root))}:2:(1|5): error\[name\]: duplicate explicit",
                                 result.stderr), result.stderr
            evidence["cases"].append({"name": "package-scalar-reexports"})
        if selected("native-file-local-macros"):
            path = source("native-file-local-macros",
                          "fn main(): i32 { let n = 20; 2 * compute!(add n, 1) }\n"
                          "macro compute {\n"
                          "    (zero) => { 0 };\n"
                          "    (add $value:ident, $delta:literal) => { $value + $delta };\n"
                          "}\n"
                          '@cfg(feature = "disabled") macro compute { (zero) => { 99 }; }\n')
            output = directory / "file-local-macro"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)

            path.write_text("macro choose { (yes) => { 42 }; }\nfn main(): i32 { choose!(no) }\n")
            for tool in (executable, native):
                result = run([tool, "check", str(path)], 1)
                assert f"{path}:2:18: error[macro]" in result.stderr, result.stderr

            path.write_text("macro echo { ($value:ident) => { $value }; }\n"
                            "fn main(): i32 { echo!(missing) }\n")
            result = run([native, "check", str(path)], 1)
            assert f"{path}:2:24: error[name]" in result.stderr, result.stderr

            path.write_text("macro value { () => { name }; }\n"
                            "fn main(): i32 { let name = 42; value!() }\n")
            result = run([native, "check", str(path)], 1)
            assert f"{path}:1:1: error[feature]" in result.stderr, result.stderr
            evidence["cases"].append({"name": "native-file-local-macros"})
        if selected("native-macro-imports"):
            library = directory / "macro-library"
            for name in ("core", "std"):
                (library / name).mkdir(parents=True, exist_ok=True)
            core = library / "core" / "module.mt"
            core.write_text("pub macro adjust { ($n:ident) => { $n + 1 }; }\n"
                            "macro hidden { ($n:ident) => { $n }; }\n"
                            "pub macro future { ($n:expr) => { $n }; }\n"
                            "pub fn adjust(n: i32): i32 { n + 1 }\n")
            std = library / "std" / "module.mt"
            std.write_text("pub import core.{adjust as bump, future};\n")
            path = source("native-macro-imports", "import std.bump as inc;\n"
                          "fn main(): i32 { let n = 20; inc!(n) + std.bump!(n) + inc(n) - 21 }\n")
            options = ["--library-dir", str(library)]
            output = directory / "macro-import-program"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output), *options], env=llvm_env)
                run([str(output)], 42)
            path.write_text("fn main(): i32 { core.hidden!(missing) }\n")
            for tool in (executable, native):
                result = run([tool, "check", str(path), *options], 1)
                assert f"{path}:1:18: error[name]" in result.stderr, result.stderr
            path.write_text("fn main(): i32 { std.future!(value) }\n")
            result = run([native, "check", str(path), *options], 1)
            assert f"{core}:3:1: error[feature]" in result.stderr, result.stderr
            evidence["cases"].append({"name": "native-macro-imports"})
        if selected("native-item-macro-repetition"):
            path = source("native-item-macro-repetition",
                          "fn main(): i32 { first(20) + second(20) }\n"
                          "macro helpers {\n"
                          "    ($($name:ident => $step:literal),*) => {\n"
                          "        $( fn $name(n: i32): i32 { let delta = $step; n + delta } )*\n"
                          "    };\n"
                          "}\nhelpers!(first => 1, second => 1)\n")
            output = directory / "item-macro-program"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)

            path.write_text("macro helpers { ($name:ident) => {\n"
                            "    fn $name(n: i32): i32 { n }\n"
                            "}; }\nhelpers!(n)\nfn main(): i32 { 0 }\n")
            result = run([native, "check", str(path)], 1)
            assert "error[feature]: native item macro cannot separate overlapping" in result.stderr, result.stderr
            evidence["cases"].append({"name": "native-item-macro-repetition"})
        if selected("native-nested-item-macros"):
            path = source("native-nested-item-macros",
                          "macro helpers { ($name:ident, $ty:ident) => {\n"
                          "    fn $name(value: $ty): u32 { value + 1u32 }\n"
                          "}; }\n"
                          "macro outer { ($ty:ident; $($name:ident),*) => { $( helpers!($name, $ty)\n )* }; }\n"
                          "outer!(u32; first, second)\nfn main(): i32 { (first(20) + second(20)) as i32 }\n")
            output = directory / "nested-item-macro-program"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)

            path.write_text("module Macros {\n"
                            "    macro leaf { ($name:ident) => { fn $name(): i32 { 42 } }; }\n"
                            "    pub macro entry { ($name:ident) => { leaf!($name) }; }\n"
                            "}\nimport Macros.entry\n"
                            "macro leaf { ($name:ident) => { fn $name(): i32 { 1 } }; }\n"
                            "entry!(answer)\nfn main(): i32 { answer() }\n")
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)

            path.write_text("macro step { (start, $name:ident) => { step!(finish, $name) }; "
                            "(finish, $name:ident) => { fn $name(): i32 { 42 } }; }\n"
                            "step!(start, answer)\nfn main(): i32 { answer() }\n")
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)

            path.write_text("interface Project { static fn get(): u32 }\n"
                            "extend u32 implements Project { static fn get(): u32 { 42u32 } }\n"
                            "macro projected { ($name:ident, $ty:ident) => {\n"
                            "    fn $name(): u32 { $ty.(Project).get() }\n"
                            "}; }\nprojected!(answer, u32)\nfn main(): i32 { answer() as i32 }\n")
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)

            path.write_text("macro first { () => { second!() }; }\n"
                            "macro second { () => { first!() }; }\nfirst!()\nfn main(): i32 { 0 }\n")
            chain = " -> ".join(["first!", "second!"] * 128)
            expected = (f"{path}:3:1: error[macro]: macro recursion limit of 256 exceeded "
                        f"while expanding 'first!'; expansion path: {chain}")
            for tool in (executable, native):
                result = run([tool, "check", str(path)], 1)
                assert expected in result.stderr.splitlines(), result.stderr

            path.write_text("macro leaf { ($name:ident) => { fn $name(): i32 { 0 } }; }\n"
                            "macro outer { ($callee:ident) => { $callee!(answer) }; }\n"
                            "outer!(leaf)\nfn main(): i32 { 0 }\n")
            result = run([native, "check", str(path)], 1)
            assert "error[feature]: native generated item macro calls require a fixed name" in result.stderr, result.stderr
            evidence["cases"].append({"name": "native-nested-item-macros"})
        if selected("native-assembly-selection"):
            path = source("native-assembly-selection",
                          '@cfg(feature = "machine")\n'
                          'fn machine(): Unit { unsafe { asm!("nop", strange(reg) 0) } }\n'
                          'fn main(): i32 { 42 }\n')
            run([native, "check", str(path)])
            result = run([native, "check", str(path), "--features", "machine"], 1)
            assert "error[parse]: unknown assembly operand mode" in result.stderr, result.stderr
            path.write_text(path.read_text().replace("strange(reg) 0", "options(nomem)"))
            result = run([native, "check", str(path), "--features", "machine"], 1)
            assert "error[feature]: native assembly requires an output" in result.stderr, result.stderr
            path.write_text("macro asm { () => { 42 }; }\nfn main(): i32 { asm!{} }\n")
            for tool in (executable, native):
                run([tool, "check", str(path)])
            evidence["cases"].append({"name": "native-assembly-selection"})
        if selected("native-library-source-mounts"):
            library = directory / "native-test-library"
            for root in ("core", "alloc", "std"):
                (library / root).mkdir(parents=True, exist_ok=True)
            core = library / "core" / "module.mt"
            std = library / "std" / "module.mt"
            core.write_text(
                '@cfg(feature = "app")\npub module nonexistent;\npub fn value(): i32 { 21 }\n')
            (library / "alloc" / "module.mt").write_text("pub fn value(): i32 { core.value() }\n")
            std.write_text("pub module numbers;\n")
            (library / "std" / "numbers.mt").write_text("pub fn answer(): i32 { alloc.value() * 2 }\n")
            entry = source("native-library-source-mounts",
                           "import std.{numbers as n};\nfn main(): i32 { n.answer() }\n")
            output = directory / "native-library-program"
            for tool in (executable, native):
                run([tool, "check", str(entry), "--library-dir", str(library), "--features", "app"])
                run([tool, "build", str(entry), "-o", str(output), "--library-dir", str(library)], env=llvm_env)
                run([str(output)], 42)

            core.write_text("pub fn value(): i32 { std.numbers.answer() }\n")
            rejected = run([native, "check", str(entry), "--library-dir", str(library)], 1)
            assert f"{core}:1:23: error[name]" in rejected.stderr and "core <- alloc <- std" in rejected.stderr, rejected.stderr
            std.unlink()
            rejected = run([native, "check", str(entry), "--library-dir", str(library)], 1)
            assert f"{entry}:1:8: error[name]" in rejected.stderr and "requires NAME/module.mt" in rejected.stderr, rejected.stderr
            std.symlink_to(entry)
            rejected = run([native, "check", str(entry), "--library-dir", str(library)], 1)
            assert f"{entry}:1:8: error[name]" in rejected.stderr and "more than one module identity" in rejected.stderr, rejected.stderr
            std.unlink()
            entry.write_text("@cfg(false)\nimport std.{numbers};\nfn main(): i32 { 0 }\n")
            run([native, "check", str(entry), "--library-dir", str(library)])
            entry.write_text("module std;\nimport std.{answer};\nfn main(): i32 { answer() }\n")
            (entry.parent / "std.mt").write_text("pub fn answer(): i32 { 42 }\n")
            for tool in (executable, native):
                run([tool, "check", str(entry), "--library-dir", str(library)])

            evidence["cases"].append({"name": "native-library-source-mounts"})
        if selected("native-target-profile-cfg"):
            library = directory / "target-cfg-library"
            std = library / "std"
            std.mkdir(parents=True, exist_ok=True)
            (std / "module.mt").write_text(
                '@cfg(all(target_os = "linux", target_family = "unix", target_arch = "x86_64", '
                'target_endian = "little", target_pointer_width = "64", target_feature = "sse", '
                'target_feature = "sse2", not(target_feature = "avx")))\n'
                'pub fn value(): i32 { select() }\n'
                '@cfg(debug_assertions)\nfn select(): i32 { 41 }\n'
                '@cfg(not(debug_assertions))\nfn select(): i32 { 42 }\n'
                '@cfg(any(target_os = "windows", target_arch = "aarch64"))\npub module nonexistent;\n')
            entry = source("native-target-profile-cfg", "fn main(): i32 { std.value() }\n")
            options = ["--library-dir", str(library), "--target", "x86_64-unknown-linux-gnu"]
            output = directory / "target-cfg-program"
            for tool in (executable, native):
                for profile, status in (("debug", 41), ("release", 42)):
                    args = [*options, "--profile", profile]
                    run([tool, "check", str(entry), *args])
                    run([tool, "build", str(entry), "-o", str(output), *args, "--overflow-checks", "off"], env=llvm_env)
                    run([str(output)], status)
            entry.write_text("@cfg(any(true, target_os = 1))\nfn main(): i32 { 0 }\n")
            for tool in (executable, native):
                rejected = run([tool, "check", str(entry), *options], 1)
                assert f"{entry}:1:28: error[attribute]" in rejected.stderr and "constant text value" in rejected.stderr, rejected.stderr
            rejected = run([native, "check", str(entry), "--target", "aarch64-unknown-linux-gnu"], 1)
            assert "error[feature]" in rejected.stderr and "supports only the hosted x86_64-unknown-linux-gnu target" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "native-target-profile-cfg"})
        if selected("build-native-package-entry"):
            package = directory / "selected-entry"
            package.mkdir(exist_ok=True)
            (package / "package.mettle").write_text(
                'name: "selected-entry"\nversion: "0.1.0"\n'
                'entry { main: "main.mt", other: "other.mt" }\n'
                'features { default: [], answer: [] }\n')
            (package / "main.mt").write_text("fn main(): i32 { 0 }\n")
            other = package / "other.mt"
            other.write_text('@cfg(feature = "answer")\nfn main(): i32 { 42 }\n'
                             '@cfg(not(feature = "answer"))\nfn main(): i32 { 0 }\n')
            output = directory / "selected-entry-program"
            options = ["--entry", "other", "--no-default-features", "--features", "answer", "--standalone"]
            run([executable, "check", str(package), *options])
            lock = package / "lock.mettle"
            frozen = lock.read_bytes()
            for tool in (executable, native):
                run([tool, "build", str(package), "-o", str(output), *options, "--frozen"], env=llvm_env)
                run([str(output)], 42)
                assert lock.read_bytes() == frozen
            previous = output.read_bytes()
            result = run([native, "build", str(package), "-o", str(output), "--entry", "other", "--locked"], 1)
            assert "error[lock]" in result.stderr and lock.read_bytes() == frozen and output.read_bytes() == previous
            run([native, "check", str(other), "--standalone", "--features", "answer"])
            evidence["cases"].append({"name": "build-native-package-entry"})
        if selected("package-feature-options"):
            import shutil

            fixture = directory / "feature-options"
            shutil.copytree(ROOT / "packages" / "features", fixture, dirs_exist_ok=True)
            app = fixture / "app"
            options = ["--no-default-features", "--features", "fancy,,"]
            run([executable, "check", str(app), *options])
            lock = app / "lock.mettle"
            expected_lock = lock.read_bytes()
            lock.unlink()
            run([native, "check", str(app), *options])
            assert lock.read_bytes() == expected_lock, "feature activation produced a different lock"
            actual = run([native, "check", str(app), "--no-default-features", "--locked"], 1)
            assert "error[lock]" in actual.stderr and lock.read_bytes() == expected_lock, actual.stderr
            run([native, "check", str(app), "--no-default-features"])
            assert lock.read_bytes() != expected_lock, "suppressed features did not change the lock"
            evidence["cases"].append({"name": "package-feature-options"})
        if selected("package-git-check"):
            import shutil

            fixture = directory / "git-check"
            repository = fixture / "repository"
            shutil.copytree(ROOT / "packages" / "registry" / "util" / "1.3.0", repository)
            git = ["git", "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgSign=false", "-C", str(repository)]
            run([*git, "init", "-b", "main"])
            run([*git, "config", "user.name", "Mettle fixture"])
            run([*git, "config", "user.email", "fixture@example.invalid"])
            run([*git, "add", "."])
            run([*git, "commit", "-m", "first"])
            run([*git, "tag", "first"])
            app = fixture / "app"
            (app / "src").mkdir(parents=True)
            manifest = app / "package.mettle"
            original = ('name: "git-app"\nversion: "0.1.0"\n'
                        f'dependencies {{ util {{ git: "{repository.as_uri()}", branch: "main" }} }}\n')
            manifest.write_text(original)
            (app / "src/main.mt").write_text("fn main(): i32 { util.value() - 13 }\n")
            seed_cache = fixture / "seed-cache"
            native_cache = fixture / "native-cache"
            seed_args = [str(app), "--cache-dir", str(seed_cache), "--standalone"]
            native_args = [str(app), "--cache-dir", str(native_cache), "--standalone"]
            run([executable, "check", *seed_args])
            lock = app / "lock.mettle"
            expected_lock = lock.read_bytes()
            assert b'git_selectors: ["branch=main"]' in expected_lock
            run([native, "check", *seed_args, "--frozen"])
            cold = run([native, "check", *native_args, "--offline"], 1)
            assert "offline mode has no cached repository" in cold.stderr and lock.read_bytes() == expected_lock, cold.stderr
            lock.unlink()
            run([native, "check", *native_args])
            assert lock.read_bytes() == expected_lock, "native Git resolution produced a different lock"
            (repository / "src/main.mt").write_text("pub fn value(): i32 { 14 }\n")
            run([*git, "add", "src/main.mt"])
            run([*git, "commit", "-m", "second"])
            for tool, args in ((executable, seed_args), (native, native_args)):
                moved = run([tool, "check", *args, "--locked"], 1)
                assert "--locked forbids changing it" in moved.stderr and lock.read_bytes() == expected_lock, moved.stderr
                run([tool, "check", *args, "--frozen"])
                assert lock.read_bytes() == expected_lock
            output = fixture / "git-program"
            run([native, "build", *native_args, "--frozen", "-o", str(output)], env=llvm_env)
            run([str(output)], 0)
            manifest.write_text(original.replace('branch: "main"', 'tag: "first"'))
            for tool, args in ((executable, seed_args), (native, native_args)):
                changed = run([tool, "check", *args, "--frozen"], 1)
                assert "--locked forbids changing it" in changed.stderr and lock.read_bytes() == expected_lock, changed.stderr
            evidence["cases"].append({"name": "package-git-check"})
        if selected("package-registry-check"):
            import shutil

            fixture = directory / "registry-check"
            registry = fixture / "registry"
            app = fixture / "registry-resolution" / "app"
            shutil.copytree(ROOT / "packages" / "registry", registry, dirs_exist_ok=True)
            shutil.copytree(ROOT / "packages" / "registry-resolution" / "app", app, dirs_exist_ok=True)
            run([executable, "check", str(app)])
            run([native, "check", str(app), "--locked"])
            manifest = app / "package.mettle"
            manifest.write_text(manifest.read_text().replace('registry {\n    path: "../../registry"\n}\n', ""))
            options = ["--registry", str(registry)]
            run([executable, "check", str(app), *options])
            lock = app / "lock.mettle"
            expected_lock = lock.read_bytes()
            lock.unlink()
            run([native, "check", str(app), *options])
            assert lock.read_bytes() == expected_lock, "registry resolution produced a different lock"
            (registry / "util" / "1.3.0" / "src" / "main.mt").write_text("pub fn value(): i32 { 0 }\n")
            actual = run([native, "check", str(app), *options], 1)
            assert "checksum mismatch for immutable package 'util' 1.3.0" in actual.stderr, actual.stderr
            assert lock.read_bytes() == expected_lock, "immutable source drift rewrote the lock"
            evidence["cases"].append({"name": "package-registry-check"})
        if selected("package-host-target-check"):
            import shutil

            fixture = directory / "host-target-separation"
            shutil.copytree(ROOT / "packages" / "host-target-separation", fixture, dirs_exist_ok=True)
            app = fixture / "app"
            rejected = run([native, "check", str(app)], 1)
            assert "error[feature]" in rejected.stderr and "build scripts" in rejected.stderr, rejected.stderr
            manifest = app / "package.mettle"
            manifest.write_text(manifest.read_text().split("\nbuild {", 1)[0] + "\n")
            helper = fixture / "helper" / "src" / "main.mt"
            helper.write_text('@cfg(feature = "target")\npub fn target_value(): i32 { 42 }\n')
            (app / "src" / "main.mt").write_text("fn main(): i32 { helper.target_value() - 42 }\n")
            run([executable, "check", str(app)])
            expected_lock = (app / "lock.mettle").read_bytes()
            (app / "lock.mettle").unlink()
            actual = run([native, "check", str(app)])
            assert not actual.stdout and not actual.stderr, actual.stderr
            assert (app / "lock.mettle").read_bytes() == expected_lock, "host/target locks differ"
            run([native, "check", str(app), "--locked"])
            evidence["cases"].append({"name": "package-host-target-check"})
        if selected("check-scalar-source-location"):
            path = source("check-scalar-source-location", "fn main(): i32 {\n\tmissing()\n}\n")
            reference = run([executable, "check", str(path)], 1)
            actual = run([native, "check", str(path)], 1)
            assert actual.stderr.split(": error[", 1)[0] == reference.stderr.split(": error[", 1)[0], actual.stderr
            assert actual.stderr.splitlines()[1:] == ["\tmissing()", "\t^"], actual.stderr
            evidence["cases"].append({"name": "check-scalar-source-location"})
        if selected("build-scalar-llvm"):
            path = source("build-scalar-llvm", "fn twice(n: i32): i32 { n + n }\nfn main(): i32 { twice(21) }\n")
            output = directory / "scalar.ll"
            program = directory / "scalar-program"
            command = [native, "build", str(path), "--emit", "llvm", "-o", str(output)]
            run(command + ["--profile", "release"], env=llvm_env)
            run([str(llvm / "clang"), "-Wno-override-module", str(output), "-o", str(program)])
            run([str(program)], 42)
            run(command + ["--profile", "release", "--overflow-checks", "on"], env=llvm_env)
            checked = output.read_text()
            assert "@llvm.sadd.with.overflow.i32" in checked and "@mettle_rt_panic" in checked, checked
            result = run(command, 1, env={**llvm_env, "PATH": ""})
            assert "cannot verify or publish build output" in result.stderr, result.stderr
            assert output.read_text() == checked and not list(directory.glob(".mettle-llvm-*.tmp"))
            path.write_text("fn main(): i32 { match 1 { _ => 0 } }\n")
            result = run(command, 1, env=llvm_env)
            assert "error[feature]" in result.stderr and output.read_text() == checked, result.stderr
            evidence["cases"].append({"name": "build-scalar-llvm"})
        if selected("build-native-object-layout"):
            path = source("build-native-object-layout",
                          "@layout(C)\ncopy type Header { kind: u8; next: ptr<read Header>; data: Payload }\n"
                          "copy type Payload { count: u32; flags: u8 }\n"
                          "type Sha256 { state: [u32; 8]; block: [u8; 64]; used: usize; bytes: u64 }\n"
                          "copy type EmptyTail { byte: u8; tail: [u64; 0] }\n"
                          "alias Word = u32\n"
                          "alias Pair = (bool, Word)\n"
                          "fn main(): i32 {\n"
                          "    if core.mem.size_of<Sha256>() != 112usize || core.mem.align_of<Sha256>() != 8usize { return 1 }\n"
                          "    if core.mem.size_of<EmptyTail>() != 8usize || core.mem.align_of<EmptyTail>() != 8usize { return 2 }\n"
                          "    if core.mem.size_of<Pair>() != 8usize || core.mem.align_of<Pair>() != 4usize { return 3 }\n"
                          "    (core.mem.size_of<Header>() + core.mem.align_of<Header>() +\n"
                          "        core.mem.size_of<ptr<mut Header>>() + core.mem.size_of<Unit>()) as i32 + 2\n"
                          "}\n")
            output = directory / "object-layout-program"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            path.write_text("fn main(): i32 { let core = 0; core.mem.size_of<u8>() as i32 }\n")
            for tool in (executable, native):
                run([tool, "check", str(path)], 1)
            evidence["cases"].append({"name": "build-native-object-layout"})
        if selected("build-native-copy-product-values"):
            path = source("build-native-copy-product-values",
                          "copy type Empty {}\n"
                          "copy type Payload { count: i32; active: bool }\n"
                          "copy type Envelope { payload: Payload; extra: i32; empty: Empty; unit: Unit }\n"
                          "fn choose(): bool { true }\n"
                          "fn main(): i32 {\n"
                          "    var order: i32 = 0\n"
                          "    let envelope: Envelope = if choose() {\n"
                          "        Envelope(Payload({ order = 1; 38 }, true), { order = order * 10 + 2; 4 }, Empty(), ())\n"
                          "    } else { Envelope(Payload(0, false), 0, Empty(), ()) }\n"
                          "    let copied = envelope\n"
                          "    if copied.payload.active && order == 12 { envelope.payload.count + copied.extra } else { 1 }\n"
                          "}\n")
            output = directory / "copy-product-program"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            (directory / "product_values.mt").write_text("pub copy type Envelope { pub count: i32 }\n")
            path.write_text("module product_values;\nimport product_values.Envelope as Item;\n"
                            "fn main(): i32 { let x: Item = product_values.Envelope(41); x.count + Item(1).count }\n")
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            path.write_text("copy type A { n: i32 }\ncopy type B { n: i32 }\n"
                            "copy type Outer { a: A }\nfn main(): i32 { Outer(B(42)).a.n }\n")
            run([executable, "check", str(path)], 1)
            rejected = run([native, "check", str(path)], 1)
            assert "error[type]" in rejected.stderr and "expected nominal product type" in rejected.stderr
            for declaration in ("type A { n: i32 }", "@layout(C) copy type A { n: i32 }",
                                "copy type B { next: ptr<read i32> }\ncopy type A { n: B }"):
                path.write_text(declaration + "\nfn main(): i32 { let _ = A(42); 0 }\n")
                rejected = run([native, "check", str(path)], 1)
                assert "error[feature]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-copy-product-values"})
        if selected("build-native-copy-product-signatures"):
            path = source("build-native-copy-product-signatures",
                          "module records;\n"
                          "import records.{Envelope as Packet, relay};\n"
                          "copy type Envelope { n: i32 }\n"
                          "fn forward(value: records.Envelope): Packet { return relay((), value, 2) }\n"
                          "fn main(): i32 {\n"
                          "    let original = Packet(records.Leaf(40))\n"
                          "    forward(original).inner.n + original.inner.n - 40\n"
                          "}\n")
            (directory / "records.mt").write_text(
                "pub copy type Leaf { pub n: i32 }\n"
                "pub copy type Envelope { pub inner: Leaf }\n"
                "@inline(never)\n"
                "pub fn relay(unit: Unit, value: Envelope, extra: i32): Envelope {\n"
                "    if extra == 0 { return value }\n"
                "    Envelope(Leaf(value.inner.n + extra))\n"
                "}\n")
            output = directory / "copy-product-signatures"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            for body, diagnostic in (
                ("fn main(): i32 { records.relay((), Envelope(records.Leaf(42)), 0).inner.n }",
                 "argument does not match the parameter type"),
                ("fn f(value: records.Envelope): Envelope { return value }\nfn main(): i32 { 0 }",
                 "value does not match the expected nominal product type"),
            ):
                path.write_text("module records;\ncopy type Envelope { inner: records.Leaf }\n" + body + "\n")
                rejected = run([executable, "check", str(path)], 1)
                assert "error[type]" in rejected.stderr, rejected.stderr
                rejected = run([native, "check", str(path)], 1)
                assert "error[type]" in rejected.stderr and diagnostic in rejected.stderr, rejected.stderr
            for declaration in (
                "copy type A { n: i32 }\nfn f(read value: A): i32 { value.n }",
                "copy type A { n: i32 }\nfn f(take value: A): A { value }",
                "copy type A { n: i32 }\nfn f(mut value: A): i32 { value.n }",
                "copy type A { n: i32 }\nunsafe fn f(value: A): A { value }",
                "type A { n: i32 }\nfn f(value: A): i32 { value.n }",
                "@layout(C) copy type A { n: i32 }\nfn f(value: A): i32 { value.n }",
                'copy type A { n: i32 }\nextern "C" { fn f(value: A): i32; }',
            ):
                path.write_text(declaration + "\nfn main(): i32 { 0 }\n")
                rejected = run([native, "check", str(path)], 1)
                assert "error[feature]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-copy-product-signatures"})
        if selected("build-native-region-product-layout"):
            path = source("build-native-region-product-layout", """\
copy type Site { line: usize; column: usize }
type CallerArguments<region r> { sites: read [Site] from r; next: usize }
type Exclusive<region r> { bytes: mut [u8] from r }
fn main(): i32 {
    if core.mem.size_of<CallerArguments<region static>>() == 24usize &&
        core.mem.size_of<CallerArguments>() == 24usize &&
        core.mem.align_of<CallerArguments<region static>>() == 8usize &&
        core.mem.size_of<Exclusive<region static>>() == 16usize &&
        core.mem.align_of<Exclusive<region static>>() == 8usize {
        return 42
    }
    1
}
""")
            output = directory / "region-product-layout"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            for definition, diagnostic in (
                ("type View<region r> { bytes: read [u8] from missing }", "unknown region or view source"),
                ("type View<region r, region r> { bytes: read [u8] from r }", "duplicate region parameter"),
            ):
                path.write_text(definition + "\nfn main(): i32 { 0 }\n")
                for tool in (executable, native):
                    result = run([tool, "check", str(path)], 1)
                    assert f"error[region]: {diagnostic}" in result.stderr, result.stderr
            path.write_text("copy type IoSliceMut<region r> { data: mut [u8] from r }\n")
            for tool, column, diagnostic in (
                (executable, 1, "Copy product field 'data' is not Copy"),
                (native, 40, "a Copy product cannot store an exclusive view"),
            ):
                result = run([tool, "check", str(path)], 1)
                assert f"{path}:1:{column}: error[type]: {diagnostic}" in result.stderr, result.stderr
            evidence["cases"].append({"name": "build-native-region-product-layout"})
        if selected("build-native-copy-payload-enum-layout"):
            declarations = """\
copy type Span { source: u32; begin: u32; end: u32 }
copy enum Arithmetic { Add; Subtract; Multiply; Divide; Remainder }
copy enum EmitError {
    MissingEntry;
    MissingCallerSite(Span);
    CheckedOverflow(Arithmetic, Span);
    UnsupportedArithmetic(Arithmetic, Span);
}
copy enum Mixed { Small(Span, u32); Aligned(u64) }
"""
            path = source("build-native-copy-payload-enum-layout", declarations + """\
fn main(): i32 {
    if core.mem.size_of<EmitError>() == 48usize && core.mem.align_of<EmitError>() == 4usize &&
        core.mem.size_of<Mixed>() == 32usize && core.mem.align_of<Mixed>() == 8usize {
        return 42
    }
    1
}
""")
            output = directory / "copy-payload-enum-layout"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            path.write_text("type Owned { n: i32 }\ncopy enum E { Value(Owned) }\nfn main(): i32 { 0 }\n")
            rejected = run([native, "check", str(path)], 1)
            assert re.search(r":2:21: error\[type\]: Copy enum payload is not Copy", rejected.stderr), rejected.stderr
            path.write_text("copy enum E { Empty = 1; Value(u64) }\nfn main(): i32 { 0 }\n")
            rejected = run([native, "check", str(path)], 1)
            assert re.search(r":1:21: error\[feature\]:", rejected.stderr), rejected.stderr
            evidence["cases"].append({"name": "build-native-copy-payload-enum-layout"})
        if selected("build-native-copy-payload-enum-values"):
            declarations = """\
copy type Span { source: u32; begin: u32; end: u32 }
copy enum Arithmetic { Add; Subtract; Multiply; Divide; Remainder; Scale(u8) }
copy enum EmitError {
    MissingEntry;
    MissingCallerSite(Span);
    CheckedOverflow(Arithmetic, Span);
    UnsupportedArithmetic(Arithmetic, Span);
}
"""
            path = source("build-native-copy-payload-enum-values", declarations + """\
extend Span {
    fn distance(): i32 { (self.end - self.begin) as i32 }
}
fn emit(which: i32): Unit throws EmitError {
    if which == 0 { throw EmitError.MissingEntry }
    if which == 1 { throw EmitError.MissingCallerSite(Span(9u32, 4u32, 13u32)) }
    if which == 2 { throw EmitError.CheckedOverflow(Arithmetic.Scale(12u8), Span(5u32, 1u32, 12u32)) }
    if which == 3 { throw EmitError.UnsupportedArithmetic(Arithmetic.Divide, Span(5u32, 2u32, 15u32)) }
}
fn forward(which: i32): Unit throws EmitError { try emit(which) }
fn score(error: EmitError): i32 {
    let span = 2
    let value = match error {
        EmitError.MissingEntry => span,
        EmitError.MissingCallerSite(span) => span.distance(),
        EmitError.CheckedOverflow(op, span) => match op {
            Arithmetic.Scale(factor) => factor as i32,
            _ => 99
        },
        EmitError.UnsupportedArithmetic(_, span) => (span.end - span.begin) as i32
    }
    value + span
}
fn run(which: i32): i32 {
    match (capture forward(which)) { failure(error) => score(error), success(_) => 1 }
}
fn main(): i32 { run(0) + run(1) + run(2) + run(3) + run(4) - 3 }
""")
            output = directory / "copy-payload-enum-values"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            for line, column, diagnostic in (
                ("fn wrong(): EmitError { EmitError.MissingCallerSite(Other(0u32, 0u32, 0u32)) }",
                 53, "nominal product"),
                ("fn wrong(e: EmitError): i32 { match e { EmitError.MissingCallerSite(_, _) => 1, _ => 0 } }",
                 41, "wrong number of payload fields"),
                ("fn wrong(e: EmitError): i32 { match e { EmitError.MissingCallerSite(_) => 1 } }",
                 31, "nonexhaustive match"),
            ):
                prefix = "copy type Other { source: u32; begin: u32; end: u32 }\n"
                path.write_text(declarations + prefix + line + "\nfn main(): i32 { 0 }\n")
                run([executable, "check", str(path)], 1)
                rejected = run([native, "check", str(path)], 1)
                assert re.search(rf":10:{column}: error\[type\]: [^\n]*{diagnostic}", rejected.stderr), rejected.stderr
            evidence["cases"].append({"name": "build-native-copy-payload-enum-values"})
        if selected("build-native-enum-values"):
            path = source("build-native-enum-values",
                          "module records;\n"
                          "import records.{State as Remote};\n"
                          "copy enum LocalState { Idle; Ready }\n"
                          "fn local_state(value: LocalState): LocalState { value }\n"
                          "fn forward(flag: bool, value: Remote): records.State {\n"
                          "    let next: Remote = if flag { Remote.Start } else { value }\n"
                          "    return records.relay(next)\n"
                          "}\n"
                          "fn main(): i32 {\n"
                          "    let value = records.State.Stop\n"
                          "    let _next = forward(true, value)\n"
                          "    let _again = forward(false, value)\n"
                          "    let _local = local_state(LocalState.Ready)\n"
                          "    42\n"
                          "}\n")
            (directory / "records.mt").write_text(
                "@layout(i16) pub copy enum State { Start = -2; Stop = 257 }\n"
                "pub fn relay(value: State): State { value }\n")
            output = directory / "enum-values"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            llvm_ir = directory / "enum-values.ll"
            run([native, "build", str(path), "-o", str(llvm_ir), "--emit", "llvm"], env=llvm_env)
            ir = llvm_ir.read_text()
            assert re.search(r"\bphi i16\b.*\b65534\b", ir), ir
            assert re.search(r"\bcall i16\b.*\bi16 257\b", ir), ir
            assert re.search(r"\bcall i32\b.*\bi32 1\)", ir), ir
            for invalid in (
                "fn bad(value: records.State): State { return value }",
                "fn bad(): records.State { records.relay(State.Stop) }",
                "fn bad(): records.State { records.relay(257i16) }",
            ):
                path.write_text("module records;\n@layout(i16) copy enum State { Stop = 257 }\n" +
                                invalid + "\nfn main(): i32 { 0 }\n")
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert "error[type]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-enum-values"})
        if selected("build-native-inherent-static-methods"):
            path = source("build-native-inherent-static-methods",
                          "module records;\n"
                          "import records.{Counter as Alias};\n"
                          "copy type Local { pub value: i32 }\n"
                          "extend Local { static fn new(value: i32): Local { Local(value + 1) } }\n"
                          "fn main(): i32 { Local.new(Alias.new(40).value).value }\n")
            directory.joinpath("records.mt").write_text(
                "pub copy type Counter { pub value: i32 }\n"
                "extend Counter { pub static fn new(value: i32): Counter { Counter(value + 1) } }\n")
            output = directory / "inherent-static"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            evidence["cases"].append({"name": "build-native-inherent-static-methods"})
        if selected("build-native-scalar-mut-parameters"):
            helpers = (
                "fn add(mut x: i32, by: i32): Unit { x += by }\n"
                "fn pair(mut x: i32, mut y: i32): Unit { x += 2; y = x + 1 }\n"
            )
            path = source("build-native-scalar-mut-parameters", helpers +
                          "fn relay(mut x: i32, mut y: i32): Unit {\n"
                          "    x += { add(mut (x), 10); 1 }\n"
                          "    pair(mut x, mut y)\n"
                          "}\n"
                          "fn run(flag: bool): i32 {\n"
                          "    var x = 26\n"
                          "    var y = 0\n"
                          "    while x < 27 { add(x, if flag { let _ = (x); 1 } else { 2 }) }\n"
                          "    unsafe { asm!(\"add {x:e}, 1\", x = inout(reg) x, options(pure, nomem, nostack)) }\n"
                          "    add(mut (20 + 20), 2)\n"
                          "    relay(mut x, mut y)\n"
                          "    y\n"
                          "}\n"
                          "fn main(): i32 { run(true) }\n")
            output = directory / "scalar-mut"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            for body, message in (
                ("let x = 40; add(mut x, 2); x", "mut view requires a mutable place"),
                ("var x = 40; pair(mut x, mut x); x", "conflicts with a live exclusive loan"),
                ("var x = 40; add(mut x, x); x", "conflicts with a live exclusive loan"),
                ("var x = 40; add(x, { x = 0; 2 }); x", "conflicts with a live exclusive loan"),
            ):
                path.write_text(helpers + f"fn main(): i32 {{ {body} }}\n")
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert "error[ownership]" in rejected.stderr and message in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-scalar-mut-parameters"})
        if selected("build-native-product-storage"):
            helpers = (
                "copy type Pair { left: i32; right: i32 }\n"
                "copy type State { data: Pair; other: i32 }\n"
                "fn set(mut left: i32, mut right: i32): Unit { left += 1; right += left }\n"
                "fn inspect(mut place: i32, value: Pair): Unit { place += value.right }\n"
            )
            path = source("build-native-product-storage", helpers +
                          "fn configure(mut state: State): Unit {\n"
                          "    state.data = Pair(state.other - 1, 0)\n"
                          "    set(mut (state.data.left), state.other)\n"
                          "    inspect(mut state.other, { let _ = state.other; state.data })\n"
                          "}\n"
                          "fn main(): i32 {\n"
                          "    var state = State(Pair(0, 0), 21)\n"
                          "    configure(mut state)\n"
                          "    state.other\n"
                          "}\n")
            output = directory / "product-storage"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            for call in ("set(mut state.data.left, mut state.data.left)", "inspect(mut state.data.left, state.data)"):
                path.write_text(helpers + f"fn main(): i32 {{ var state = State(Pair(0, 0), 21); {call}; state.other }}\n")
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert "error[ownership]" in rejected.stderr and "conflicts with a live exclusive loan" in rejected.stderr
            evidence["cases"].append({"name": "build-native-product-storage"})
        if selected("build-native-mutable-receivers"):
            helpers = (
                "copy type Cell { value: i32 }\n"
                "copy type Pair { left: Cell; right: Cell }\n"
                "extend Cell {\n"
                "    static fn make(n: i32): Cell { Cell(n) }\n"
                "    mut fn add(n: i32): i32 { self.value += n; self.value }\n"
                "    fn plus(receiver mut self: Self, n: i32): i32 { self.add(n) }\n"
                "}\n"
                "fn tick(mut c: Cell): i32 { c.value += 1; c.value }\n"
                "fn make_pair(mut ticks: i32): Pair { ticks += 1; Pair(Cell(10), Cell(0)) }\n"
                "fn early(mut c: Cell): i32 { c.add({ return 7 }); 0 }\n"
            )
            path = source("build-native-mutable-receivers", helpers +
                          "fn main(): i32 {\n"
                          "    var p = Cell.make(10)\n"
                          "    var q = Pair(Cell(11), Cell(10))\n"
                          "    var ticks = 0\n"
                          "    let x = (p).add(p.value)\n"
                          "    let y = (q.left).plus(tick(mut q.right))\n"
                          "    let z = (make_pair(mut ticks).left).add(ticks)\n"
                          "    let stopped = early(mut p)\n"
                          "    let w = (mut p).add(0)\n"
                          "    let temp = (mut Cell.make(20)).add(22)\n"
                          "    if z == 11 && ticks == 1 && stopped == 7 && p.value == 20 && w == 20 && temp == 42 &&\n"
                          "        q.left.value == 22 && q.right.value == 11 { x + y } else { 1 }\n"
                          "}\n")
            output = directory / "mutable-receivers"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            for call in ("p.add({ p.value = 2; 1 })", "p.add(tick(mut p))",
                         "p.add(p.add(1))", "(mut p).add(p.value)"):
                path.write_text(helpers + f"fn main(): i32 {{ var p = Cell(1); {call} }}\n")
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert "error[ownership]" in rejected.stderr and "conflicts with a live exclusive loan" in rejected.stderr
            evidence["cases"].append({"name": "build-native-mutable-receivers"})
        if selected("build-native-read-receivers"):
            helpers = (
                "copy type Cell { value: i32 }\n"
                "copy type Pair { left: Cell; right: Cell }\n"
                "extend Cell {\n"
                "    fn get(n: i32): i32 { self.value + n }\n"
                "    fn peek(receiver read self: Self): i32 { self.get(0) }\n"
                "    mut fn bump(n: i32): i32 { self.value += n; self.value }\n"
                "}\n"
                "extend Pair { fn total(n: i32): i32 { self.left.peek() + self.right.peek() + n } }\n"
                "fn owned(p: Pair, choose: bool): i32 {\n"
                "    if choose { p.left.get(p.left.value) } else { (read p.right).get(0) }\n"
                "}\n"
                "fn temporary(mut ticks: i32): Pair { ticks += 1; Pair(Cell(1), Cell(0)) }\n"
                "fn mix(mut value: i32, n: i32): i32 { value += n; value }\n"
                "fn cancel(mut cell: Cell): i32 { cell.get(cell.bump({ return 3 })) }\n"
            )
            path = source("build-native-read-receivers", helpers +
                          "fn main(): i32 {\n"
                          "    let a = Cell(3)\n"
                          "    var q = Pair(Cell(7), Cell(9))\n"
                          "    var ticks = 0\n"
                          "    let n = owned(q, true)\n"
                          "    let changed = q.left.bump(q.total(0))\n"
                          "    let sibling = q.left.get(q.right.bump(1))\n"
                          "    let nested = q.left.get(q.left.peek())\n"
                          "    let fixed = (mut q.left).get(0)\n"
                          "    let done = (read temporary(mut ticks).left).get(ticks)\n"
                          "    if sibling == 33 && nested == 46 && fixed == 23 && ticks == 1 && cancel(q.left) == 3 && q.left.peek() == 23 {\n"
                          "        n + changed + done + (read a).peek()\n"
                          "    } else { 1 }\n"
                          "}\n")
            output = directory / "read-receivers"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            for call, mode in (
                ("q.left.get({ q.left.peek(); q.left.value = 2; 1 })", "read"),
                ("q.total(q.right.bump(1))", "read"),
                ("mix(mut q.left.value, q.left.peek())", "exclusive"),
                ("(mut q.left).get(q.left.value)", "exclusive")
            ):
                path.write_text(helpers + f"fn main(): i32 {{ var q = Pair(Cell(1), Cell(2)); {call} }}\n")
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert "error[ownership]" in rejected.stderr and f"conflicts with a live {mode} loan" in rejected.stderr
            path.write_text(helpers + "extend Cell { fn bad(): i32 { self.value = 2; self.value } }\nfn main(): i32 { 0 }\n")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[ownership]" in rejected.stderr and "cannot write through a read parameter" in rejected.stderr
            evidence["cases"].append({"name": "build-native-read-receivers"})
        if selected("build-native-inline-namespaces"):
            path = source("build-native-inline-namespaces",
                          "fn base(): i32 { 3 }\n"
                          "module core { pub fn extra(): i32 { 2 } }\n"
                          "@cfg(false) module Outer { module missing; }\n"
                          "module Outer {\n"
                          "    const N: i32 = 30\n"
                          "    module records;\n"
                          "    pub parent module Inner {\n"
                          "        import super.records.bump\n"
                          "        macro six { () => { 6 }; }\n"
                          "        fn sibling(): i32 { six!() }\n"
                          "        pub fn value(): i32 { self.sibling() + bump(super.N) + super.super.base() + core.extra() }\n"
                          "    }\n"
                          "}\n"
                          "import Outer.Inner as Chosen\n"
                          "fn main(): i32 { Chosen.value() }\n")
            directory.joinpath("Outer").mkdir()
            directory.joinpath("Outer", "records.mt").write_text("pub fn bump(n: i32): i32 { n + 1 }\n")
            output = directory / "inline-namespaces"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            for text, line, diagnostic in (
                ("module Outer {\n    fn secret(): i32 { 42 }\n}\nfn main(): i32 { Outer.secret() }\n",
                 4, "function is private"),
                ("fn outer(): i32 { 42 }\nmodule Inner {\n    pub fn value(): i32 { outer() }\n}\nfn main(): i32 { Inner.value() }\n",
                 3, "unresolved function"),
                ("module Outer {}\nmodule Outer {}\nfn main(): i32 { 0 }\n", 2, "duplicate module"),
            ):
                path.write_text(text)
                rejected = run([executable, "check", str(path)], 1)
                assert "error[name]" in rejected.stderr, rejected.stderr
                rejected = run([native, "check", str(path)], 1)
                assert f"{path}:{line}:" in rejected.stderr and f"error[name]: {diagnostic}" in rejected.stderr, rejected.stderr
            path.write_text("pub module Pin {\n"
                            "    pub const fn static_ref<T: unsized>(value: read T from static): pinned read T from static {\n"
                            "        unsafe { core.pin.Pin.new_unchecked(value) }\n"
                            "    }\n}\nfn main(): i32 { 0 }\n")
            rejected = run([native, "check", str(path)], 1)
            assert f"{path}:2:" in rejected.stderr and "error[feature]" in rejected.stderr, rejected.stderr
            path.write_text("module First { pub copy type Value { pub n: i32 } }\n"
                            "module Second {\n"
                            "    pub copy type Value { pub n: i32 }\n"
                            "    pub fn read_value(value: Value): i32 { value.n }\n"
                            "}\nfn main(): i32 { Second.read_value(First.Value(42)) }\n")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert f"{path}:6:" in rejected.stderr and "error[type]" in rejected.stderr, rejected.stderr
            path.write_text("module Here {\n"
                            "    copy type Site { file: read [u8] from static; line: u64; column: u64 }\n"
                            "    macro here { () => { core.intrinsics.caller_location<Site>().line }; }\n"
                            "    pub fn location(): i32 { let core = 0i32; here!() as i32 }\n"
                            "}\nfn main(): i32 { Here.location() }\n")
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 4)
            path.write_text("module Here {\n"
                            "    copy type Site { file: read [u8] from static; line: u64; column: u64 }\n"
                            "    pub macro here { () => { fn location(): u64 { core.intrinsics.caller_location<Site>().line } }; }\n"
                            "}\n"
                            "import Here.here\n"
                            "copy type Site { wrong: i32 }\n"
                            "here!{}\n"
                            "fn main(): i32 { location() as i32 }\n")
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 7)
            path.write_text("module Here {\n"
                            "    pub copy type Site { file: read [u8] from static; line: u64; column: u64 }\n"
                            "    pub fn location(): Site { core.intrinsics.caller_location<Site>() }\n"
                            "}\nfn main(): i32 { Here.location().line as i32 }\n")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert f"{path}:5:" in rejected.stderr and "error[name]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-inline-namespaces"})
        if selected("build-native-enum-layout"):
            path = source("build-native-enum-layout",
                          "module tags;\nimport tags.Ordering as Order;\n"
                          "@layout(C) copy type Record { head: u8; tag: Order }\n"
                          "enum Empty {}\n"
                          "enum PackageOption { Accepted; Invalid; Other }\n"
                          "enum Codes { Less = -1i32; Equal; Greater }\n"
                          "fn main(): i32 {\n"
                          "    if core.mem.size_of<Empty>() == 0usize && core.mem.align_of<Empty>() == 1usize &&\n"
                          "        core.mem.size_of<PackageOption>() == 4usize && core.mem.align_of<PackageOption>() == 4usize &&\n"
                          "        core.mem.size_of<Codes>() == 4usize && core.mem.align_of<Codes>() == 4usize {\n"
                          "        (core.mem.size_of<Record>() + core.mem.align_of<Order>()) as i32 + 36\n"
                          "    } else { 0 }\n"
                          "}\n")
            (directory / "tags.mt").write_text(
                "@layout(i16) pub copy enum Ordering { Less = -1; Equal; Greater }\n")
            output = directory / "enum-layout"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            evidence["cases"].append({"name": "build-native-enum-layout"})
        if selected("build-native-thin-callable"):
            path = source("build-native-thin-callable", """\
fn plus(value: i32): i32 { value + 1 }
fn twice(value: i32): i32 { value * 2 }

@inline(never)
fn select_and_call(flag: bool, value: i32, left: fn(i32): i32, right: fn(i32): i32): i32 {
    let target = if flag { left } else { right }
    target(value)
}

fn main(): i32 {
    let left: fn(i32): i32 = plus
    let right: fn(i32): i32 = twice
    let a = select_and_call(true, 20, left, right)
    let b = select_and_call(false, 10, left, right)
    a + b + 1
}
""")
            output = directory / "thin-callable"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            for declarations, expression, diagnostic in (
                ("fn target(value: bool): i32 { if value { 1 } else { 0 } }",
                 "let ptr: fn(i32): i32 = target; ptr(0)", "function item does not match the callable contract"),
                ("fn target(value: i32): i32 { value }",
                 "let ptr: fn(i32): i32 = target; ptr(false)", "argument does not match"),
                ("fn target(value: i32): i32 throws i32 { throw value }",
                 "let ptr: fn(i32): i32 = target; ptr(0)", "function item does not match the callable contract"),
                ("fn target(value: i32): i32 throws i32 { throw value }",
                 "let ptr: fn(i32): i32 throws bool = target; 0", "function item does not match the callable contract"),
            ):
                path.write_text(f"{declarations}\nfn main(): i32 {{ {expression} }}\n")
                rejected = run([native, "check", str(path)], 1)
                assert "error[type]" in rejected.stderr and diagnostic in rejected.stderr, rejected.stderr
            path.write_text("""\
fn plus(value: i32): i32 throws i32 {
    if value < 0 { throw 7 }
    value + 1
}

fn twice(value: i32): i32 throws i32 {
    if value < 0 { throw 14 }
    value * 2
}

@inline(never)
fn route(flag: bool, value: i32, left: fn(i32): i32 throws i32, right: fn(i32): i32 throws i32): i32 throws i32 {
    let target = if flag { left } else { right }
    try target(value)
}

fn main(): i32 {
    let left: fn(i32): i32 throws i32 = plus
    let right: fn(i32): i32 throws i32 = twice
    let a = match (capture route(true, 20, left, right)) { success(value) => value, failure(_) => 1 }
    let b = match (capture route(false, -1, left, right)) { success(_) => 2, failure(error) => error }
    let c = match (capture left(-1)) { success(_) => 3, failure(error) => error }
    a + b + c
}
""")
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            path.write_text("""\
fn target(value: i32): i32 throws i32 { throw value }
fn main(): i32 {
    let ptr: fn(i32): i32 throws i32 = target
    ptr(0)
}
""")
            rejected = run([native, "check", str(path)], 1)
            assert "error[effects]" in rejected.stderr and "throwing call requires try or capture" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-thin-callable"})
        if selected("build-native-stored-callable"):
            library = directory / "stored-callable-library"
            core = library / "core"
            core.mkdir(parents=True)
            (core / "module.mt").write_text("pub module text\n")
            (core / "text.mt").write_text("pub type Text { bytes: [u8] }\n")
            path = source("build-native-stored-callable", """\
import core.text.Text

extern "C" { unsafe fn strerror(code: i32): ptr<read u8> }

copy type WriteError { code: i32 }
copy type Sink { total: i32; context: ptr<read u8>; write: fn(ptr<read u8>, read Text): i32 throws WriteError }
copy type Field { render: fn(ptr<read u8>, usize, mut Sink): i32 throws WriteError }

fn write(context: ptr<read u8>, read text: Text): i32 throws WriteError {
    if text.is_empty() { throw WriteError(22) }
    let first = unsafe { context.read_unaligned() }
    (first as i32) - 65 + text.len() as i32
}

fn render(value: ptr<read u8>, meta: usize, mut sink: Sink): i32 throws WriteError {
    if meta == 0usize { try (sink.write)(value, "") }
    else {
        let count = try (sink.write)(sink.context, "ok")
        sink.total += count
        count
    }
}

@inline(never)
fn dispatch(field: Field, ptr_value: ptr<read u8>, meta: usize, mut sink: Sink): i32 throws WriteError {
    try (field.render)(ptr_value, meta, mut sink)
}

fn main(): i32 {
    let ptr_value = unsafe { strerror(0) }
    var sink = Sink(0, ptr_value, write)
    let field = Field(render)
    let a = match (capture dispatch(field, ptr_value, 1usize, mut sink)) {
        success(value) => value, failure(_) => 1
    }
    let b = match (capture dispatch(field, ptr_value, 0usize, mut sink)) {
        success(_) => 2, failure(error) => error.code
    }
    if sink.total == a { a + b } else { 3 }
}
""")
            output = directory / "stored-callable"
            for tool, tool_options in ((executable, []), (native, ["--library-dir", str(library)])):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output), *tool_options], env=llvm_env)
                    run([str(output)], 42, env={"LC_ALL": "C"})
            for declarations, expression, phase in (
                ("copy type State { sum: i32 }\nfn update(mut a: State, mut b: State): i32 { a.sum + b.sum }",
                 "let ptr: fn(mut State, mut State): i32 = update; var state = State(21); ptr(mut state, mut state)", "ownership"),
                ("copy type A { value: i32 }\ncopy type B { value: i32 }\nfn update(mut a: A): i32 { a.value }",
                 "let ptr: fn(mut B): i32 = update; 0", "type"),
                ("copy type A { value: i32 }\ncopy type B { value: i32 }\nfn fail(): i32 throws A { throw A(0) }",
                 "let ptr: fn(): i32 throws B = fail; 0", "type"),
            ):
                path.write_text(f"{declarations}\nfn main(): i32 {{ {expression} }}\n")
                run([executable, "check", str(path)], 1)
                rejected = run([native, "check", str(path)], 1)
                assert f"error[{phase}]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-stored-callable"})
        if selected("build-native-typed-failure"):
            path = source("build-native-typed-failure",
                          "module records;\n"
                          "copy type Trace { value: i32 }\n"
                          "copy type State { trace: Trace }\n"
                          "fn route(mut trace: i32, fail: bool): i32 throws u8 {\n"
                          "    var state = State(Trace(0))\n"
                          "    try records.tick(mut state.trace.value)\n"
                          "    trace += state.trace.value\n"
                          "    try add({ trace += 1; 19 }, records.value(fail), { trace += 10; 2 })\n"
                          "}\n"
                          "fn add(a: i32, b: i32, c: i32): i32 { a + b + c }\n"
                          "fn main(): i32 { 0 }\n")
            (directory / "records.mt").write_text(
                "pub fn tick(mut trace: i32): Unit throws u8 { trace += 1 }\n"
                "pub fn value(fail: bool): i32 throws u8 { if fail { try stop() } else { 21 } }\n"
                "fn stop(): Never throws u8 { throw 7 }\n")
            body = path.read_text().rsplit("fn main()", 1)[0]
            reference = source("frozen-typed-failure", body +
                               "fn main(): i32 {\n"
                               "    var trace = 0\n"
                               "    let success(42) = capture route(mut trace, false) else { return 1 }\n"
                               "    if trace != 12 { return 2 }\n"
                               "    trace = 0\n"
                               "    let failure(7) = capture route(mut trace, true) else { return 3 }\n"
                               "    if trace == 2 { 42 } else { 4 }\n"
                               "}\n")
            output = directory / "typed-failure-probe"
            artifact = directory / "typed-failure.ll"
            for profile in ("debug", "release"):
                run([executable, "build", str(reference), "--profile", profile, "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
                run([native, "build", str(path), "--emit", "llvm", "--profile", profile, "-o", str(artifact)], env=llvm_env)
                emitted = artifact.read_text()
                found = re.search(r"^define internal \{ i1, i32, i8 \} (@[\w.]+)\(ptr %p0, i1 %p1\)", emitted, re.M)
                assert found, emitted
                route = found[1]
                artifact.write_text(emitted.replace("define i32 @main()", "define internal i32 @probe.original()", 1)
                                    + f"""
define i32 @main() {{
  %trace = alloca i32
  store i32 0, ptr %trace
  %ok = call {{ i1, i32, i8 }} {route}(ptr %trace, i1 false)
  %ok.tag = extractvalue {{ i1, i32, i8 }} %ok, 0
  %ok.value = extractvalue {{ i1, i32, i8 }} %ok, 1
  %ok.trace = load i32, ptr %trace
  store i32 0, ptr %trace
  %bad = call {{ i1, i32, i8 }} {route}(ptr %trace, i1 true)
  %bad.tag = extractvalue {{ i1, i32, i8 }} %bad, 0
  %bad.error = extractvalue {{ i1, i32, i8 }} %bad, 2
  %bad.trace = load i32, ptr %trace
  %tags = icmp ne i1 %ok.tag, %bad.tag
  %good.tag = and i1 %tags, %bad.tag
  %value = icmp eq i32 %ok.value, 42
  %error = icmp eq i8 %bad.error, 7
  %payloads = and i1 %value, %error
  %all.ran = icmp eq i32 %ok.trace, 12
  %stopped = icmp eq i32 %bad.trace, 2
  %order = and i1 %all.ran, %stopped
  %returned = and i1 %good.tag, %payloads
  %correct = and i1 %returned, %order
  %status = select i1 %correct, i32 42, i32 1
  ret i32 %status
}}
""")
                run([str(llvm / "clang++"), f"--ld-path={llvm / 'ld.lld'}", "-Wno-override-module",
                     "-O2" if profile == "release" else "-O0", str(artifact), runtime, "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            for declaration, message in (
                ("fn f(): i32 throws u8 { let _ = get(); 0 }", "throwing call requires try or capture"),
                ("fn f(): i32 throws u16 { try get() }", "propagated error must match the declared throws type"),
                ("fn f(): i32 { throw 7u8 }", "throw requires an explicit throws contract"),
                ("fn f(): i32 throws u8 { try 42 }", "try/capture requires a typed throwing expression"),
            ):
                path.write_text("fn get(): i32 throws u8 { throw 7 }\n" + declaration + "\nfn main(): i32 { 0 }\n")
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert f"{path}:2:" in rejected.stderr and f"error[effects]: {message}" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-typed-failure"})
        if selected("build-native-nominal-typed-failure"):
            (directory / "records.mt").write_text(
                "pub copy type Packet { pub unit: Unit; pub bytes: read [u8] from static }\n"
                "pub copy type Other { pub unit: Unit; pub bytes: read [u8] from static }\n"
                "@layout(i16) pub copy enum Status { Good = 41; Bad = -7 }\n"
                "@layout(i16) pub copy enum OtherStatus { Good = 41; Bad = -7 }\n"
                "pub fn make(fail: bool): Packet throws Status {\n"
                "    if fail { throw Status.Bad }; Packet((), b\"*\")\n"
                "}\n"
                "pub fn send(fail: bool): Status throws Packet {\n"
                "    if fail { throw Packet((), b\"*\") }; Status.Good\n"
                "}\n")
            for name, result, error, remote in (
                ("product", "Packet", "Status", "make"),
                ("enum", "Status", "Packet", "send"),
            ):
                body = ("module records;\nimport records.{Packet, Status};\n"
                        f"fn route(fail: bool): {result} throws records.{error} {{ try records.{remote}(fail) }}\n"
                        "fn packet_value(value: Packet): i32 { let _ = value.unit; value.bytes[0] as i32 }\n"
                        "fn status_value(value: Status): i32 { match value { Status.Good => 41, Status.Bad => 7 } }\n")
                path = source(f"native-nominal-throws-{name}", body + "fn main(): i32 { 0 }\n")
                success_check = "packet_value(ok) == 42" if name == "product" else "status_value(ok) == 41"
                error_check = "status_value(err) == 7" if name == "product" else "packet_value(err) == 42"
                reference = source(f"frozen-nominal-throws-{name}", body +
                                   "fn main(): i32 {\n"
                                   "    let success(ok) = capture route(false) else { return 1 }\n"
                                   "    let failure(err) = capture route(true) else { return 2 }\n"
                                   f"    if {success_check} && {error_check} {{ 42 }} else {{ 3 }}\n"
                                   "}\n")
                output = directory / "nominal-throws"
                artifact = directory / "nominal-throws.ll"
                for profile in ("debug", "release"):
                    run([executable, "build", str(reference), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
                    run([native, "build", str(path), "--emit", "llvm", "--profile", profile, "-o", str(artifact)], env=llvm_env)
                    emitted = artifact.read_text()
                    found = re.search(r"^define internal (\{ i1, ([\w%.]+), ([\w%.]+) \}) (@[\w.]+)\(i1 %p0\)", emitted, re.M)
                    assert found, emitted
                    outcome, success_type, error_type, route = found.groups()
                    scorer = {}
                    for payload in (success_type, error_type):
                        score = re.search(rf"^define internal i32 (@[\w.]+)\({re.escape(payload)} %p0\)", emitted, re.M)
                        assert score, emitted
                        scorer[payload] = score[1]
                    expected = (42, 7) if name == "product" else (41, 42)
                    artifact.write_text(emitted.replace("define i32 @main()", "define internal i32 @probe.original()", 1)
                                        + f"""
define i32 @main() {{
  %ok = call {outcome} {route}(i1 false)
  %bad = call {outcome} {route}(i1 true)
  %ok.tag = extractvalue {outcome} %ok, 0
  %bad.tag = extractvalue {outcome} %bad, 0
  %different = icmp ne i1 %ok.tag, %bad.tag
  %tags = and i1 %different, %bad.tag
  br i1 %tags, label %payload, label %wrong
wrong:
  ret i32 1
payload:
  %ok.value = extractvalue {outcome} %ok, 1
  %bad.value = extractvalue {outcome} %bad, 2
  %yes = call i32 {scorer[success_type]}({success_type} %ok.value)
  %no = call i32 {scorer[error_type]}({error_type} %bad.value)
  %ok.payload = icmp eq i32 %yes, {expected[0]}
  %bad.payload = icmp eq i32 %no, {expected[1]}
  %payloads = and i1 %ok.payload, %bad.payload
  %exit = select i1 %payloads, i32 42, i32 3
  ret i32 %exit
}}
""")
                    run([str(llvm / "clang++"), f"--ld-path={llvm / 'ld.lld'}", "-Wno-override-module",
                         "-O2" if profile == "release" else "-O0", str(artifact), runtime, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            for declaration, phase in (
                ("fn wrong(): Unit throws records.Packet { throw records.Other((), b\"*\") }", "type"),
                ("fn wrong(): Unit throws records.Status { throw records.OtherStatus.Bad }", "type"),
                ("fn wrong(): records.Status throws records.Other { try records.send(false) }", "effects"),
                ("fn wrong(): records.Packet throws records.OtherStatus { try records.make(false) }", "effects"),
            ):
                path.write_text(f"module records;\n{declaration}\nfn main(): i32 {{ 0 }}\n")
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert f"{path}:2:" in rejected.stderr and f"error[{phase}]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-nominal-typed-failure"})
        if selected("build-native-default-arguments"):
            (directory / "records.mt").write_text("""\
extern "C" { unsafe fn putchar(code: i32): i32; }
const BASE: i32 = 17
pub fn trace(code: i32, value: i32): i32 {
    let _ = unsafe { putchar(code) }
    value
}
fn hidden(value: i32): i32 { trace(67, value + BASE) }
pub fn combine(a: i32, b: i32 = hidden(a), c: i32 = trace(68, a + b)): i32 { b + c }
pub fn same_name(BASE: i32 = { return BASE }): i32 { BASE }
""")
            path = source("build-native-default-arguments", """\
module records;
fn main(): i32 {
    let BASE = 100
    let _ = BASE
    let first = records.combine(records.trace(65, 1))
    let second = records.combine(records.trace(69, 2), records.trace(70, 1), records.trace(71, 2))
    first + second + records.same_name() - 15
}
""")
            output = directory / "default-arguments"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    result = run([str(output)], 42)
                    assert result.stdout == "ACDEFG", result.stdout
            path.write_text('extern "C" { fn _exit(status: i32): Never; }\n'
                            'fn stop(status: i32): Never { _exit(status) }\n'
                            'fn f(a: i32 = stop(42), b: i32 = stop(99)): i32 { a + b }\n'
                            'fn main(): i32 { f() }\n')
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            path.write_text("""\
extern "C" { unsafe fn putchar(code: i32): i32; }
fn mark(code: i32, value: i32): i32 {
    let _ = unsafe { putchar(code) }
    value
}
fn choose(fails: bool, a: i32 = mark(65, 20), b: i32 = mark(66, a + 1)): i32 throws i32 {
    if fails { throw a + b }
    a + b
}
fn pass(): i32 throws i32 { try choose(false) }
fn main(): i32 {
    let ok = match capture pass() { success(n) => n, failure(_) => { return 1 } }
    let error = match capture choose(true, mark(67, 1)) { failure(n) => n, success(_) => { return 2 } }
    let explicit = match capture choose(false, 2, 3) { success(n) => n, failure(_) => { return 3 } }
    ok + error + explicit - 7
}
""")
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    result = run([str(output)], 42)
                    assert result.stdout == "ABCB", result.stdout
            path.write_text("""\
copy type Check { value: i32 }
fn report(check: Check, read bytes: [u8], result: i32 = check.value + bytes.len() as i32): i32 {
    result
}
fn main(): i32 { report(Check(40), read b"ab") }
""")
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            for declaration, phase in (
                ("fn unused(x: i32 = false): i32 { x }", "type"),
                ("fn unused(x: i32 = y, y: i32 = 1): i32 { x + y }", "name"),
                ("fn unused(x: i32 = 1, y: i32): i32 { x + y }", "type"),
                ("fn unused(x: i32 = unsafe { 1 }): i32 { x }", "feature"),
                ("fn f(x: i32, y: i32 = x): i32 { y }\nfn unused(): i32 { f() }", "type"),
            ):
                path.write_text(declaration + "\nfn main(): i32 { 0 }\n")
                rejected = run([native, "check", str(path)], 1)
                assert f"error[{phase}]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-default-arguments"})
        if selected("build-native-borrowed-default"):
            path = source("build-native-borrowed-default", """\
copy type Record { value: i32 }
fn adjust(read first: Record, read second: Record = Record(first.value + 1)): i32 {
    first.value + second.value
}
fn adjust_bytes<region r>(read bytes: [u8] from r, read record: Record = Record(bytes[0usize] as i32)): i32 {
    record.value + bytes.len() as i32
}
fn from_bytes(read bytes: [u8]): i32 { adjust_bytes(bytes) }
fn main(): i32 {
    adjust(read Record(10)) + from_bytes(b"\\x14")
}
""")
            output = directory / "borrowed-default"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            evidence["cases"].append({"name": "build-native-borrowed-default"})
        if selected("build-native-text"):
            library = directory / "text-library"
            core = library / "core"
            core.mkdir(parents=True)
            (core / "module.mt").write_text("pub module text\n")
            (core / "text.mt").write_text("pub type Text { bytes: [u8] }\n")
            path = source("build-native-text", r'''import core.text.Text as Detail
fn measure(read input: core.text.Text): i32 { input.len() as i32 }
fn byte_count(read bytes: [u8]): i32 { bytes.len() as i32 }
fn report(read detail: Detail = ""): i32 {
    if detail.is_empty() { 30 } else { measure(read detail) }
}
fn main(): i32 {
    let block = """
        ab
        cd
        """
    report() + report("\u{e9}\u{1f642}\n") + report(block) + byte_count(b"\xff") - 1
}
''')
            output = directory / "text-program"
            options = ["--library-dir", str(library)]
            for tool, tool_options in ((executable, []), (native, options)):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output), *tool_options], env=llvm_env)
                    run([str(output)], 42)
            for text, diagnostic in (
                ('fn size(read text: core.text.Text): i32 { text.len() as i32 }\nfn main(): i32 { size(b"x") }', "error[type]"),
                ('fn size(read text: [u8]): i32 { text.len() as i32 }\nfn main(): i32 { size("x") }', "error[type]"),
                ('copy type Text { value: i32 }\nfn size(read text: Text): i32 { 0 }\nfn main(): i32 { size("") }', "error[feature]"),
                ('fn size(read text: core.text.Text): i32 { text[0] as i32 }\nfn main(): i32 { 0 }', "Text cannot be indexed by an integer"),
                ('fn escape(read text: core.text.Text): read core.text.Text from static { text }\nfn main(): i32 { 0 }', "error[region]"),
                (r'fn main(): i32 { "\u{d800}".len() as i32 }', "invalid Unicode scalar escape"),
            ):
                path.write_text(text + "\n")
                rejected = run([native, "check", str(path), *options], 1)
                assert diagnostic in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-text"})
        if selected("build-native-format-piece"):
            library = directory / "format-piece-library"
            core = library / "core"
            core.mkdir(parents=True)
            (core / "module.mt").write_text("pub module text\npub module slice\n")
            (core / "text.mt").write_text("pub type Text { bytes: [u8] }\n")
            (core / "slice.mt").write_text("""\
copy type Raw { data: ptr<read u8>; len: usize }
pub const fn data(read bytes: [u8]): ptr<read u8> {
    let fat = core.ptr.from_ref(bytes)
    let raw = unsafe { core.mem.transmute<Raw>(fat) }
    raw.data
}
""")
            path = source("build-native-format-piece", """\
import core.text.Text
import core.slice

copy type Piece { data: ptr<read u8>; len: usize }
fn piece(read text: Text): Piece {
    let bytes = text.as_bytes()
    Piece(slice.data(bytes), bytes.len())
}

fn main(): i32 {
    let first = piece("éA")
    let empty = piece("")
    let bytes = "aB".as_bytes()
    let offset = slice.data(read bytes[1usize..])
    let last = unsafe { first.data.add(2usize).read_unaligned() }
    let next = unsafe { offset.read_unaligned() }
    if first.len == 3usize && empty.len == 0usize && last == 65u8 && next == 66u8 { 42 } else { 1 }
}
""")
            output = directory / "format-piece"
            for tool, tool_options in ((executable, []), (native, ["--library-dir", str(library)])):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output), *tool_options], env=llvm_env)
                    run([str(output)], 42)
            evidence["cases"].append({"name": "build-native-format-piece"})
        if selected("build-native-static-text"):
            library = directory / "static-text-library"
            core = library / "core"
            core.mkdir(parents=True)
            (core / "module.mt").write_text("pub module text\n")
            (core / "text.mt").write_text("pub type Text { bytes: [u8] }\n")
            path = source("build-native-static-text", """\
import core.text.Text as Label
copy enum Phase { Parse; Type }
fn parse_label(): read Label from static { "parse" }
fn phase_name(phase: Phase): read core.text.Text from static {
    match phase { Phase.Parse => parse_label(), Phase.Type => "type" }
}
fn choose(flag: bool): read Label from static {
    if flag { return phase_name(Phase.Parse) }
    if !flag { phase_name(Phase.Type) } else { "fallback" }
}
fn score(first: bool, phase: Phase, read supplied: Label): i32 {
    let by_if = if first { choose(first) } else { read supplied }
    let by_match = match phase { Phase.Parse => read supplied, Phase.Type => choose(first) }
    by_if.len() as i32 * 2 + by_match.len() as i32
}
fn main(): i32 {
    score(true, Phase.Parse, "source") + score(false, Phase.Type, "borrowed") +
        choose(true).len() as i32 + choose(false).len() as i32 - 3
}
""")
            output = directory / "static-text-program"
            options = ["--library-dir", str(library)]
            for tool, tool_options in ((executable, []), (native, options)):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output), *tool_options], env=llvm_env)
                    run([str(output)], 42)
            for parameter, body in (("bool", 'if flag { "static" } else { read text }'),
                                    ("Flag", 'return match flag { Flag.Yes => "static", Flag.No => read text }')):
                path.write_text("import core.text.Text\ncopy enum Flag { Yes; No }\n"
                                f"fn escape(flag: {parameter}, read text: Text): read Text from static {{ {body} }}\n"
                                "fn main(): i32 { 0 }\n")
                rejected = run([native, "check", str(path), *options], 1)
                assert "error[region]" in rejected.stderr and "borrowed Text" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-static-text"})
        if selected("build-native-static-text-fields"):
            library = directory / "static-text-field-library"
            core = library / "core"
            core.mkdir(parents=True)
            (core / "module.mt").write_text("pub module text\n")
            (core / "text.mt").write_text("pub type Text { bytes: [u8] }\n")
            helpers = """\
import core.text.Text as Message
pub copy type Span { pub source: u32; pub begin: u32; pub end: u32 }
pub copy type Report { phase: u32; pub span: Span; message: read Message from static }
extend Report {
    pub fn detail(): read core.text.Text from static { self.message }
}
fn measure(read message: Message): i32 { message.len() as i32 }
fn phase_message(short: bool): read Message from static { if short { "parse" } else { "ownership" } }
fn make(short: bool): Report { Report(2u32, Span(0u32, 4u32, 19u32), phase_message(short)) }
"""
            main = """\
fn main(): i32 {
    let first = make(true)
    let second = make(false)
    if core.mem.size_of<Report>() != 32usize || core.mem.align_of<Report>() != 8usize {
        return 1
    }
    first.phase as i32 + (first.span.end - first.span.begin) as i32 +
        measure(first.detail()) + measure(second.message) + measure(make(false).message) + 2
}
"""
            path = source("build-native-static-text-fields", helpers + main)
            output = directory / "static-text-fields"
            options = ["--library-dir", str(library)]
            for tool, tool_options in ((executable, []), (native, options)):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output), *tool_options], env=llvm_env)
                    run([str(output)], 42)
            for extra, phase, diagnostic in (
                ("fn wrong(read text: Message): Report { Report(0u32, Span(0u32, 0u32, 0u32), read text) }\n",
                 "region", "borrowed Text"),
                ('fn wrong(): Report { Report(0u32, Span(0u32, 0u32, 0u32), read b"parse") }\n',
                 "type", "expected Text type"),
                ("copy type Text { size: usize }\ncopy type Impostor { message: read Text from static }\n",
                 "feature", "does not support"),
            ):
                path.write_text(helpers + extra + "fn main(): i32 { 0 }\n")
                rejected = run([native, "check", str(path), *options], 1)
                assert f"error[{phase}]" in rejected.stderr and diagnostic in rejected.stderr, rejected.stderr
                if phase != "feature":
                    run([executable, "check", str(path)], 1)
            (directory / "reports.mt").write_text(helpers)
            path.write_text("module reports;\nfn leak(value: reports.Report): read core.text.Text from static { value.message }\n"
                            "fn main(): i32 { 0 }\n")
            for tool, tool_options in ((executable, []), (native, options)):
                rejected = run([tool, "check", str(path), *tool_options], 1)
                assert "error[name]" in rejected.stderr and "private" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-static-text-fields"})
        if selected("build-native-stored-outcome"):
            path = source("build-native-stored-outcome", """\
copy type Packet { value: i32; unit: Unit; bytes: read [u8] from static }
@layout(i16) copy enum Status { Good = 41; Bad = -7 }

fn route(fail: bool, mut calls: i32): Packet throws Status {
    calls += 1
    if fail { throw Status.Bad }
    Packet(19, (), b"a")
}

fn propagate(fail: bool, mut calls: i32): Packet throws Status { try route(fail, mut calls) }

fn score(value: Outcome<Packet, Status>): i32 {
    1 + match value {
        failure(status) => match status { Status.Good => 0, Status.Bad => 20 },
        success(packet) => { let _ = packet.unit; packet.value + (packet.bytes[0] as i32 - 97) }
    }
}

fn same(ok: bool): Outcome<i32, i32> { if ok { success(1) } else { failure(1) } }
fn unit(): Outcome<Unit, Unit> { failure(()) }

fn main(): i32 {
    var calls: i32 = 0
    let good: Outcome<Packet, Status> = capture (route(false, mut calls))
    let bad = capture propagate(true, mut calls)
    let a = score(good)
    let b = score(bad)
    let c = match same(a == 20) { success(x) => x, failure(_) => 100 }
    let d = match same(b == 0) { success(_) => 100, failure(x) => x }
    let e = match unit() { success(_) => 100, failure(u) => { let _ = u; 0 } }
    if calls == 2 { a + b + c + d + e - 1 } else { 1 }
}
""")
            output = directory / "stored-outcome"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            for declaration, phase in (
                ("fn wrong(): Outcome<Packet, i32> { success(Other(1)) }", "type"),
                ("fn wrong(x: Outcome<Packet, Other>): Outcome<Other, Packet> { x }", "type"),
                ("fn wrong(x: Outcome<i32, i32>): i32 { match x { failure(n) => n } }", "type"),
                ("fn wrong(x: Outcome<i32, i32>): i32 { match x { success(n) => n, success(_) => 0 } }", "type"),
                ("fn wrong(): Unit { let _ = capture not_throwing() }", "effects"),
                ("fn wrong(): i32 throws i32 { try { let _ = capture sink(atom()); atom() } }", "feature"),
            ):
                path.write_text("copy type Packet { n: i32 }\ncopy type Other { n: i32 }\n"
                                "fn not_throwing(): i32 { 0 }\nfn atom(): i32 throws i32 { throw 7 }\n"
                                "fn sink(x: i32): i32 throws i32 { x }\n" + declaration + "\nfn main(): i32 { 0 }\n")
                rejected = run([native, "check", str(path)], 1)
                assert f"{path}:6:" in rejected.stderr and f"error[{phase}]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-stored-outcome"})
        if selected("build-native-owned-outcome"):
            path = source("build-native-owned-outcome", """\
type Value { value: i32 }
type Problem { code: i32 }

fn leaf(fail: bool): Value throws Problem {
    if fail { throw Problem(99) }
    Value(42)
}

fn relay(take input: Outcome<Value, Problem>): Value throws Problem {
    match take input {
        success(value) => { return take value },
        failure(error) => { throw take error }
    }
}

fn via(fail: bool): Value throws Problem {
    let pending = capture leaf(fail)
    try relay(take pending)
}

fn score(fail: bool): i32 {
    let pending = capture via(fail)
    match take pending {
        success(value) => value.value,
        failure(error) => error.code
    }
}

fn main(): i32 {
    if score(false) == 42 && score(true) == 99 { 42 } else { 1 }
}
""")
            output = directory / "owned-outcome"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            evidence["cases"].append({"name": "build-native-owned-outcome"})
        if selected("build-native-owned-optional"):
            path = source("build-native-owned-optional", """\
type Value { value: i32 }
type Problem { code: i32 }

fn leaf(mode: i32): Value? throws Problem {
    if mode == 1 { throw Problem(99) }
    if mode == 2 { return none }
    present(Value(42))
}

fn relay(mode: i32): Value? throws Problem {
    try leaf(mode)
}

fn score(mode: i32): i32 {
    let pending = capture relay(mode)
    match take pending {
        success(value) => match take value {
            present(payload) => payload.value,
            none => 17
        },
        failure(error) => error.code
    }
}

fn main(): i32 {
    if score(0) != 42 { return 1 }
    if score(1) != 99 { return 2 }
    if score(2) != 17 { return 3 }
    42
}
""")
            output = directory / "owned-optional"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            evidence["cases"].append({"name": "build-native-owned-optional"})
        if selected("build-native-generic-effects"):
            path = source("build-native-generic-effects", """\
fn choose<T>(take value: T, fail: bool): T throws i32 {
    if fail { throw 17 } else { take value }
}

fn forward(fail: bool): i32 throws i32 {
    try choose<i32>(25, fail)
}

fn main(): i32 {
    let value = match capture forward(false) {
        success(result) => result,
        failure(_) => { return 1 }
    }
    let error = match capture choose<i32>(25, true) {
        success(_) => { return 2 },
        failure(problem) => problem
    }
    value + error
}
""")
            output = directory / "generic-effects"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            path.write_text("fn rejected<T>(take value: T): T throws i32 {\n    throw false\n}\nfn main(): i32 { 0 }\n")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert f"{path}:2:" in rejected.stderr and "error[type]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-generic-effects"})
        if selected("build-native-effectful-owner-cleanup"):
            path = source("build-native-effectful-owner-cleanup", """\
extern "C" {
    unsafe fn note_drop(marker: i32): Unit
    unsafe fn drop_total(): i32
}

copy type Global {}
type Guard<A> {
    marker: i32
    drop { unsafe { note_drop(self.marker) } }
}

fn make<A>(fail: bool): Guard<A> throws i32 {
    if fail { throw 7 } else { Guard(41) }
}

fn exercise(fail: bool): i32 throws i32 {
    let guard = try make<Global>(fail)
    11
}

fn register(take guard: Guard<Global>): Unit { let _ = take guard }
fn main(): i32 {
    let failed = capture exercise(true)
    let error = match take failed { success(_) => 1, failure(error) => error }
    if error != 7 || unsafe { drop_total() } != 0 { return 2 }
    let succeeded = capture exercise(false)
    let value = match take succeeded { success(value) => value, failure(_) => 3 }
    if value == 11 && unsafe { drop_total() } == 41 { 42 } else { 4 }
}
""")
            counter = directory / "effectful-owner-counter.c"
            counter.write_text("static int total;\nvoid note_drop(int n) { total += n; }\n"
                               "int drop_total(void) { return total; }\n")
            foreign = directory / "effectful-owner-counter.o"
            obj = directory / "effectful-owner.o"
            output = directory / "effectful-owner"
            run([str(llvm / "clang"), "-c", str(counter), "-o", str(foreign)], env=llvm_env)
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--emit", "object", "--profile", profile, "-o", str(obj)], env=llvm_env)
                    run([str(llvm / "clang++"), f"--ld-path={llvm / 'ld.lld'}",
                         str(obj), str(foreign), runtime, "-pthread", "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            evidence["cases"].append({"name": "build-native-effectful-owner-cleanup"})
        if selected("build-native-optional-fields"):
            helpers = """\
pub copy type Span { pub file: u32; pub begin: u32; pub end: u32 }
pub copy type Origin { pub start: usize; pub spelling: Span; invocation: Span?; pub reference: bool }
@layout(i16) copy enum Code { Value = 9 }
copy type Flags { code: Code?; enabled: bool?; ready: Unit? }

extend Origin {
    pub fn location(): Span? { self.invocation }
}

fn score(value: Span?): i32 {
    while let present(site) = value { return (site.end - site.begin) as i32 }
    0
}

fn flags(value: Flags): i32 {
    while let present(code) = value.code, let present(enabled) = value.enabled, let present(_) = value.ready {
        return if enabled { match code { Code.Value => 9 } } else { 0 }
    }
    0
}
"""
            main = """\
fn main(): i32 {
    let span = Span(1u32, 2u32, 35u32)
    let stored = Origin(5usize, span, present(span), true)
    let missing = Origin(6usize, span, none, false)
    if core.mem.size_of<Span?>() != 16usize || core.mem.align_of<Span?>() != 4usize ||
        core.mem.size_of<Origin>() != 40usize || core.mem.align_of<Origin>() != 8usize ||
        core.mem.size_of<Flags>() != 20usize || core.mem.align_of<Flags>() != 4usize {
        return 1
    }
    score(stored.location()) + score(missing.invocation) +
        flags(Flags(present(Code.Value), present(true), present(()))) + flags(Flags(none, none, none))
}
"""
            path = source("build-native-optional-fields", helpers + main)
            output = directory / "optional-fields"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            for text, diagnostic in (
                ("copy type Cycle { next: Cycle? }\n", "recursive by-value product"),
                ("copy type Span { offset: u32 }\ncopy type Other { offset: u32 }\n"
                 "copy type Origin { invocation: Span? }\n"
                 "fn make(): Origin { Origin(present(Other(0u32))) }\n", "expected nominal product type"),
            ):
                path.write_text(text + "fn main(): i32 { 0 }\n")
                rejected = run([native, "check", str(path)], 1)
                assert "error[type]" in rejected.stderr and diagnostic in rejected.stderr, rejected.stderr
            directory.joinpath("origins.mt").write_text(helpers)
            path.write_text("module origins;\nfn leak(value: origins.Origin): origins.Span? { value.invocation }\n"
                            "fn main(): i32 { 0 }\n")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[name]" in rejected.stderr and "private" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-optional-fields"})
        if selected("build-native-optional-while"):
            path = source("build-native-optional-while", """\
copy type Packet { amount: usize }
@layout(i16) copy enum Status { Good = 7; Bad = -9 }

fn next(mut cursor: usize): usize? {
    cursor += 1
    if cursor < 4 { return present(cursor) }
    none
}

fn pulse(mut guards: i32): Unit? {
    guards += 1
    present(())
}

fn score(value: usize?): i32 {
    var gate = true
    var result = 0
    while let present(value) = value, gate {
        result = value as i32
        gate = false
    }
    result
}

fn nominal(packet: Packet?, status: Status?): i32 {
    while let present(data) = packet, let present(code) = status {
        return match code { Status.Good => data.amount as i32, Status.Bad => 0 }
    }
    0
}

fn main(): i32 {
    var cursor = 0usize
    var guards = 0
    var sum = 0
    let value = 8usize
    while let present(value) = next(mut cursor), let present(_) = pulse(mut guards), value != 9 {
        if value == 1 { continue }
        sum += value as i32
    }
    if cursor != 4 || guards != 3 { return 1 }
    score(present(26)) + score(none) + nominal(present(Packet(3)), present(Status.Good)) + value as i32 + sum
}
""")
            output = directory / "optional-while"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            for declaration, phase in (
                ("fn wrong(): Packet? { present(Other(1)) }", "type"),
                ("fn wrong(): usize { while let present(x) = next() { break }; x }", "name"),
                ("fn wrong(): Unit { while let present(1) = next() {} }", "feature"),
                ("fn wrong(): usize?? { none }", "feature"),
            ):
                path.write_text("copy type Packet { n: i32 }\ncopy type Other { n: i32 }\n"
                                "fn next(): usize? { none }\n" + declaration + "\nfn main(): i32 { 0 }\n")
                rejected = run([native, "check", str(path)], 1)
                assert f"{path}:4:" in rejected.stderr and f"error[{phase}]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-optional-while"})
        if selected("build-native-enum-patterns"):
            path = source("build-native-enum-patterns",
                          "module records;\nimport records.Ordering as Order;\n"
                          "fn diverge(n: Order): i32 {\n"
                          "    match n { Order.Less => { return 0 }, _ => { return 20 } }\n"
                          "}\n"
                          "fn main(): i32 {\n"
                          "    var count = 0\n"
                          "    let input = Order.Greater\n"
                          "    let records = 20\n"
                          "    let result = match { count += 1; input } {\n"
                          "        records.Ordering.Less() | Order.Greater => records,\n"
                          "        Order.Equal => { return 1 },\n"
                          "        _ => 0,\n"
                          "    }\n"
                          "    var cursor = 0\n"
                          "    while let Order.Greater = { cursor += 1; if cursor < 3 { input } else { Order.Equal } },\n"
                          "        { count += 1; true } {}\n"
                          "    if cursor != 3 { return 3 }\n"
                          "    if let Order.Equal = input { return 2 }\n"
                          "    if let Order.Less | Order.Greater = input,\n"
                          "        let _ = { count += 1; input } {\n"
                          "        result + diverge(input) + count - 2\n"
                          "    } else { 0 }\n"
                          "}\n")
            (directory / "records.mt").write_text(
                "@layout(i16) pub copy enum Ordering { Less = -3; Equal = 2; Greater = 17; Other = 42 }\n")
            output = directory / "enum-patterns"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            for pattern, marker, diagnostic in (
                ("Order.Less => 0", "match", "nonexhaustive match"),
                ("_ => 0, Order.Less => 1", "Order.Less => 1", "unreachable match arm"),
                ("Order.Less | Order.Less | _ => 0", "Order.Less | _", "unreachable or-pattern alternative"),
                ("Other.Less => 0, _ => 1", "Other.Less", "enum pattern does not match the scrutinee type"),
            ):
                body = f"fn main(): i32 {{ match Order.Less {{ {pattern} }} }}\n"
                path.write_text("module records;\nimport records.Ordering as Order;\n"
                                "@layout(i16) copy enum Other { Less = -3 }\n" + body)
                column = body.index(marker) + 1
                rejected = run([native, "check", str(path)], 1)
                assert f"{path}:4:{column}: error[type]: {diagnostic}" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-enum-patterns"})
        if selected("build-native-inline-hints"):
            path = source("build-native-inline-hints",
                          "@inline\nfn hint(): i32 { 12 }\n"
                          "@inline(always)\nfn always(): i32 { 13 }\n"
                          "@inline( never )\nfn never(): i32 { 17 }\n"
                          "fn main(): i32 { hint() + always() + never() }\n")
            output = directory / "inline-hints.ll"
            for compiler in (executable, native):
                run([compiler, "build", str(path), "--emit", "llvm", "-o", str(output)], env=llvm_env)
                emitted = output.read_text()
                for attribute in ("inlinehint", "alwaysinline", "noinline"):
                    assert re.search(r"\b" + attribute + r"\b", emitted), emitted
            definitions = [line for line in emitted.splitlines() if line.startswith("define internal i32 @mettle.0.")]
            assert [line.split("uwtable", 1)[1] for line in definitions] == [
                " inlinehint {", " alwaysinline {", " noinline {", " {"
            ], definitions
            evidence["cases"].append({"name": "build-native-inline-hints"})
        if selected("build-native-typed-safe-interface"):
            path = source("build-native-typed-safe-interface", """\
copy enum SeekFrom { Start(i32), Current(i32) }
copy type Fault { code: i32 }
interface Seek {
    mut fn seek(pos: SeekFrom): i32 throws Fault;
    mut fn relative(delta: i32): i32 throws Fault { try self.seek(SeekFrom.Current(delta)) }
}
copy type Cursor { offset: i32 }
extend Cursor { mut fn seek(pos: SeekFrom): i32 { 0 } }
extend Cursor implements Seek {
    mut fn seek(pos: SeekFrom): i32 throws Fault {
        match pos {
            SeekFrom.Start(value) => { self.offset = value; value },
            SeekFrom.Current(delta) => {
                if delta < 0 { throw Fault(9) }
                self.offset += delta
                self.offset
            }
        }
    }
}
fn main(): i32 {
    var file = Cursor(7)
    match capture Cursor.(Seek).relative(mut file, 35) {
        success(value) => { if value != 42 || file.offset != 42 { return 1 } },
        failure(_) => { return 2 }
    }
    match capture Cursor.(Seek).relative(mut file, -1) {
        success(_) => 3,
        failure(fault) => if fault.code == 9 && file.offset == 42 { 42 } else { 4 }
    }
}
""")
            output = directory / "typed-safe-interface"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            evidence["cases"].append({"name": "build-native-typed-safe-interface"})
        if selected("build-native-explicit-interface-receiver"):
            contract = "interface Adjust { fn add(receiver mut self: Self, delta: i32): Unit; }\n"
            method = "    fn add(receiver mut self: Self, delta: i32): Unit { self.value += delta }\n"
            path = source("build-native-explicit-interface-receiver", contract + """\
copy type Counter { value: i32 }
extend Counter implements Adjust {
""" + method + """\
}
fn main(): i32 {
    var counter = Counter(1)
    Counter.(Adjust).add(mut counter, 41)
    counter.value
}
""")
            output = directory / "explicit-interface-receiver"
            program = path.read_text()
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            path.write_text(program.replace(method, "    fn add(receiver read self: Self, delta: i32): Unit {}\n"))
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert re.search(r":4:\d+: error\[type\]", rejected.stderr), rejected.stderr
            evidence["cases"].append({"name": "build-native-explicit-interface-receiver"})
        if selected("build-native-mutable-receiver-result"):
            contract = """\
copy type Device { seen: i32 }
interface Reader {
    mut fn advance(delta: i32): Unit;
    fn by_ref<region r>(receiver mut self: Self from r): mut Self from r { mut self }
}
"""
            method = "    mut fn advance(delta: i32): Unit { self.seen += delta }\n"
            explicit = ("    fn by_ref<region backing>(receiver mut self: Self from backing): "
                        "mut Self from backing { mut self }\n")
            implementation = "extend Device implements Reader {\n" + method
            main = """\
fn main(): i32 {
    var first = Device(1)
    var second = Device(1)
    var early = Device.(Reader).by_ref(mut first)
    var late = Device.(Reader).by_ref(mut second)
    early.advance(19)
    first.seen += 1
    late.advance(20)
    first.seen + second.seen
}
"""
            path = source("build-native-mutable-receiver-result", contract + implementation + "}\n" + main)
            output = directory / "mutable-receiver-result"
            for witness in ("", explicit):
                path.write_text(contract + implementation + witness + "}\n" + main)
                for tool in (executable, native):
                    run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            overlap = main.replace("    early.advance(19)\n    first.seen += 1",
                                   "    first.seen += 1\n    early.advance(19)")
            escape = explicit.replace("{ mut self }", "{ var temporary = Device(self.seen); mut temporary }")
            for program, diagnostic in (
                (contract + implementation + "}\n" + overlap, "ownership"),
                (contract + implementation + escape + "}\nfn main(): i32 { 0 }\n", "region"),
            ):
                path.write_text(program)
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert f"error[{diagnostic}]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-mutable-receiver-result"})
        if selected("build-native-generic-mutable-reborrow"):
            contract = """\
interface CoreError {}
copy type Formatter { count: i32 }
extend Formatter implements CoreError {}
fn advance(mut f: Formatter): bool {
    f.count += 2
    true
}
fn inspect<E: CoreError + unsized>(read value: E, mut f: Formatter): bool { advance(mut f) }
fn inspect_type<E: CoreError>(mut value: E, read witness: E): bool { true }
fn set_flag<E: CoreError>(read value: E, mut flag: bool): bool {
    let previous = flag
    flag = true
    previous
}
fn byte_len<E: CoreError>(read value: E, read bytes: [u8]): usize { bytes.len() }
"""
            main = """\
fn main(): i32 {
    let value = Formatter(0)
    var formatter = Formatter(40)
    var flag = false
    if inspect(read value, mut formatter) &&
        inspect_type(mut formatter, read value) &&
        inspect_type<Formatter>(mut formatter, read value) &&
        !set_flag(read value, mut flag) && flag &&
        byte_len(read value, b"abc") == 3usize { formatter.count } else { 0 }
}
"""
            path = source("build-native-generic-mutable-reborrow", contract + main)
            output = directory / "generic-mutable-reborrow"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            path.write_text(contract + main.replace("inspect(read value,", "inspect(read formatter,"))
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[ownership]" in rejected.stderr and "read loan" in rejected.stderr, rejected.stderr
            path.write_text(contract + main.replace("inspect_type(mut formatter, read value)",
                                                   "inspect_type(mut formatter, read formatter)"))
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[ownership]" in rejected.stderr and "exclusive loan" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-generic-mutable-reborrow"})
        if selected("build-native-generic-throwing-mut-witness"):
            path = source("build-native-generic-throwing-mut-witness", """\
module output {
    pub interface Sink {
        mut fn send(read bytes: [u8]): usize throws u8;
    }
    pub copy type Counter { pub count: usize }
    extend Counter implements Sink {
        mut fn send(read bytes: [u8]): usize throws u8 {
            if bytes.len() == 0usize { throw 7u8 }
            self.count += bytes.len()
            self.count
        }
    }
}
fn send<S: output.Sink>(mut sink: S, read bytes: [u8]): usize throws u8 {
    let result = capture sink.send(bytes)
    match take result {
        success(count) => count,
        failure(error) => throw error
    }
}
fn main(): i32 {
    var sink = output.Counter(39usize)
    let result = capture send(mut sink, b"")
    let error = match take result {
        success(_) => { return 1 },
        failure(error) => error
    }
    let result = capture send(mut sink, b"abc")
    let count = match take result {
        success(count) => count,
        failure(_) => { return 2 }
    }
    if error == 7u8 && count == sink.count { count as i32 } else { 3 }
}
""")
            output = directory / "generic-throwing-mut-witness"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            path.write_text(path.read_text().replace("capture sink.send(bytes)", "capture sink.missing(bytes)"))
            for tool in (executable, native):
                assert "method" in run([tool, "check", str(path)], 1).stderr
            evidence["cases"].append({"name": "build-native-generic-throwing-mut-witness"})
        if selected("build-native-compact-init"):
            program = """\
type Buffer { bytes: [u8; 2]; count: i32 }
extend Buffer {
    init(early: bool) {
        self.bytes = [2u8; 2]
        if early {
            self.count = self.bytes[1usize] as i32
            return
        }
        self.count = 38
    }
}
fn main(): i32 {
    var first = Buffer(true)
    let second = Buffer(false)
    first.count += first.bytes[0usize] as i32
    first.count + second.count
}
"""
            path = source("build-native-compact-init", program)
            output = directory / "compact-init"
            for tool in (executable, native):
                run([tool, "check", str(path)])
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            for rejected, diagnostic in (
                (program.replace("            self.count = self.bytes[1usize] as i32\n", ""),
                 "constructor field may be uninitialized"),
                (program.replace("self.bytes[1usize] as i32", "self.count"),
                 "constructor field may be uninitialized"),
                (program.replace("Buffer(true)", "Buffer([2u8; 2], 2)"),
                 "function argument count does not match its parameters"),
            ):
                path.write_text(rejected)
                for tool in (executable, native):
                    for command in (["check", str(path)], ["build", str(path), "-o", str(output)]):
                        result = run([tool, *command], 1, env=llvm_env)
                        assert "error[type]" in result.stderr, result.stderr
                        if tool == native and native != executable:
                            assert diagnostic in result.stderr, result.stderr
            evidence["cases"].append({"name": "build-native-compact-init"})
        if selected("build-native-consuming-witness"):
            contract = """\
type Source { amount: i32 }
type Wrapper<T> { inner: T }
interface Reader {
    take fn wrap(): Wrapper<Self> where Self: Sized { Wrapper(self) }
}
extend Source implements Reader {}
"""
            main = """\
fn main(): i32 {
    let source = Source(42)
    let wrapped = source.wrap()
    wrapped.inner.amount
}
"""
            path = source("build-native-consuming-witness", contract + main)
            output = directory / "consuming-witness"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            for invalid in (
                main.replace("    wrapped.inner.amount", "    let _ = source.wrap()\n    wrapped.inner.amount"),
                """\
fn borrow(read source: Source): i32 {
    let wrapped = source.wrap()
    wrapped.inner.amount
}
fn main(): i32 {
    let source = Source(42)
    borrow(read source)
}
""",
            ):
                path.write_text(contract + invalid)
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert re.search(r":\d+:\d+: error\[ownership\]", rejected.stderr), rejected.stderr
            evidence["cases"].append({"name": "build-native-consuming-witness"})
        if selected("build-native-generic-consuming-witness"):
            contract = """\
type First { value: i32 }
type Second { value: i32; extra: i32 }
interface Reader {
    take fn replace<R: Reader>(take second: R): R where Self: Sized { take second }
}
extend First implements Reader {}
extend Second implements Reader {}
"""
            main = """\
fn main(): i32 {
    let first = First(1)
    let second = Second(10, 10)
    let forward = first.replace(take second)
    let reversed = forward.replace(First(22))
    let initial = First(0)
    let repeated = initial.replace(Second(10, 10))
    reversed.value + repeated.value + repeated.extra
}
"""
            path = source("build-native-generic-consuming-witness", contract + main)
            output = directory / "generic-consuming-witness"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            use = "    reversed.value + repeated.value + repeated.extra"
            for program, diagnostic in (
                (contract.replace("extend Second implements Reader {}\n", "") + main, "type"),
                (contract + main.replace(use, "    first.value"), "ownership"),
                (contract + main.replace(use, "    second.value"), "ownership"),
            ):
                path.write_text(program)
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert f"error[{diagnostic}]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-generic-consuming-witness"})
        if selected("build-native-ordered-consuming-product"):
            contract = """\
type First { value: i32 }
type Second { value: i32; extra: i32 }
type Chain<A: Reader, B: Reader> { second: B; adjustment: i32; first: A }
interface Reader {
    take fn chain<R: Reader>(take second: R): Chain<Self, R> where Self: Sized {
        Chain(second, 2, self)
    }
}
extend First implements Reader {}
extend Second implements Reader {}
"""
            main = """\
fn main(): i32 {
    let first = First(10)
    let second = Second(50, 30)
    let result: Chain<First, Second> = first.chain(take second)
    let reversed = Second(60, 7).chain(First(20))
    if reversed.first.extra != 7 || reversed.second.value != 20 { return 1 }
    result.first.value + result.second.extra + result.adjustment
}
"""
            path = source("build-native-ordered-consuming-product", contract + main)
            output = directory / "ordered-consuming-product"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            use = "    result.first.value + result.second.extra + result.adjustment"
            for program, diagnostic in (
                (contract.replace("Chain(second, 2, self)", "Chain(self, 2, second)") + main, "type"),
                (contract + main.replace(use, "    first.value"), "ownership"),
                (contract + main.replace(use, "    second.value"), "ownership"),
            ):
                path.write_text(program)
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert f"error[{diagnostic}]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-ordered-consuming-product"})
        if selected("check-native-character-associated-bound"):
            program = """\
interface Source { type Item }
copy type Input {}
@fallback
extend Input implements Source { type Item = char }
extend Input implements Source { type Item = u32 }
fn collect<I: Source<Item = char>>(): bool { true }
fn forward<I: Source<Item = char>>(): bool { collect<I>() }
fn main(): i32 { if forward<Input>() { 42 } else { 1 } }
"""
            path = source("check-native-character-associated-bound", program)
            for tool in (executable, native):
                run([tool, "check", str(path)])
            path.write_text(program.replace("type Item = char", "type Item = bool"))
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[type]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "check-native-character-associated-bound"})
        if selected("build-native-character-scalars"):
            path = source("build-native-character-scalars", r"""const ASCII: char = 42u8 as char
const SCALARS: [char; 2] = [ASCII, '\u{10ffff}']
fn replace(mut value: char, next: char): Unit { value = next }
fn widen(value: u8): char { value as char }
fn scalar(value: char): u32 { value as u32 }
fn main(): i32 {
    var value = SCALARS[0usize]
    replace(mut value, '\u{fffd}')
    if value < SCALARS[1usize] && scalar(value) == 65533u32 && value > widen(255u8) {
        scalar(SCALARS[0usize]) as i32
    } else { 1 }
}
""")
            output = directory / "character-scalars"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            for invalid in (
                "fn wrong(value: u32): char { value as char }\n",
                "fn wrong(value: char): u32 { value }\n",
                "fn wrong(a: char, b: char): char { a + b }\n",
            ):
                path.write_text(invalid + "fn main(): i32 { 0 }\n")
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert re.search(r":1:\d+: error\[type\]", rejected.stderr), rejected.stderr
            evidence["cases"].append({"name": "build-native-character-scalars"})
        if selected("build-native-array-field-places"):
            record = "type Buffer { words: [u32; 8]; bytes: [u8; 64] }\n"
            path = source("build-native-array-field-places", record + """\
fn combine(mut words: [u32; 8], read bytes: [u8]): Unit {
    words[0usize] = words[0usize] + bytes[0usize] as u32
}
extend Buffer {
    mut fn update(): Unit {
        self.words = [0u32; 8]
        self.bytes[5usize] = 33u8
        combine(mut self.words, read self.bytes[5usize..6usize])
    }
}
fn score(read buffer: Buffer, index: usize): u32 { buffer.words[index] }
fn main(): i32 { 0 }
""")
            output = directory / "array-field-places.ll"
            for tool in (executable, native):
                run([tool, "build", str(path), "--emit", "llvm", "-o", str(output)], env=llvm_env)
            path.write_text(record + "fn wrong(read buffer: Buffer): Unit { buffer.words[0usize] = 42u32 }\n"
                            "fn main(): i32 { 0 }\n")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert re.search(r":2:\d+: error\[ownership\]", rejected.stderr), rejected.stderr
            evidence["cases"].append({"name": "build-native-array-field-places"})
        if selected("build-native-shared-region-witness"):
            record = "copy type IoSlice<region r> { data: read [u8] from r }\n"
            program = """\
copy type Fault { code: i32 }
copy type Device { seen: i32 }
interface Write {
    mut fn write_one<region r>(read bytes: IoSlice<region r>): i32 throws Fault;
}
extend Device implements Write {
    mut fn write_one<region backing>(read bytes: IoSlice<region backing>): i32 throws Fault {
        if bytes.data.len() == 0usize { throw Fault(7) }
        self.seen = first(read bytes.data)
        self.seen
    }
}
fn first(read bytes: [u8]): i32 { bytes[0usize] as i32 }
fn send<region r>(mut device: Device, read raw: [u8] from r): i32 {
    let bytes = IoSlice(read raw)
    match capture Device.(Write).write_one(mut device, read bytes) {
        success(result) => if device.seen == result { result } else { 1 },
        failure(fault) => if fault.code == 7 { 2 } else { 3 }
    }
}
fn main(): i32 {
    var device = Device(0)
    let result = send(mut device, b"*")
    if result == 42 && send(mut device, b"") == 2 && device.seen == 42 { 42 } else { 4 }
}
"""
            path = source("build-native-shared-region-witness", record + program)
            output = directory / "shared-region-witness"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            path.write_text(record + program.replace("IoSlice<region r>):", "IoSlice<region missing>):", 1))
            for tool, column in ((executable, 37), (native, 59)):
                result = run([tool, "check", str(path)], 1)
                assert f"{path}:5:{column}: error[region]: unknown region or view source" in result.stderr, result.stderr
            path.write_text(record + record.replace("IoSlice", "OtherSlice") +
                            program.replace("IoSlice<region backing>", "OtherSlice<region backing>", 1))
            for tool, column, diagnostic in (
                (executable, 9, "implementation method contract does not match interface"),
                (native, 5, "method signature does not match the interface"),
            ):
                result = run([tool, "check", str(path)], 1)
                assert f"{path}:9:{column}: error[type]: {diagnostic}" in result.stderr, result.stderr
            evidence["cases"].append({"name": "build-native-shared-region-witness"})
        if selected("build-native-exclusive-region-witness"):
            path = source("build-native-exclusive-region-witness", """\
type IoSliceMut<region r> { data: mut [u8] from r }
copy type Fault { code: i32 }
copy type Device {}
interface Reader {
    mut fn read_one<region r>(mut output: IoSliceMut<region r>, read input: [u8]): i32 throws Fault;
}
fn stamp(mut bytes: [u8], read input: [u8]): Unit {
    bytes[0usize] = 42u8
}
fn first(read bytes: [u8]): i32 { bytes[0usize] as i32 }
extend Device implements Reader {
    mut fn read_one<region backing>(mut output: IoSliceMut<region backing>, read input: [u8]): i32 throws Fault {
        stamp(mut output.data, input)
        first(read output.data)
    }
}
fn main(): i32 {
    var device = Device()
    var input = [0u8; 1]
    let result = match capture Device.(Reader).read_one(mut device, IoSliceMut(mut input), b"") {
        success(result) => result,
        failure(_) => 1
    }
    if input[0usize] as i32 == result { result } else { 2 }
}
""")
            output = directory / "exclusive-region-witness"
            program = path.read_text()
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            for original, conflict, line in (
                ("stamp(mut output.data, input)", "stamp(mut output.data, read output.data)", 13),
                ('IoSliceMut(mut input), b""', "IoSliceMut(mut input), read input", 20),
            ):
                path.write_text(program.replace(original, conflict))
                for tool in (executable, native):
                    result = run([tool, "check", str(path)], 1)
                    assert re.search(fr":{line}:\d+: error\[ownership\]", result.stderr), result.stderr
            evidence["cases"].append({"name": "build-native-exclusive-region-witness"})
        if selected("build-native-scoped-byte-slice-witness"):
            path = source("build-native-scoped-byte-slice-witness", """\
copy type Fault { code: i32 }
copy type Device { seen: usize }
interface Transfer {
    mut fn read_some(mut bytes: [u8]): usize throws Fault;
    mut fn write_some(read bytes: [u8]): usize throws Fault;
}
fn stamp(mut bytes: [u8]): Unit {
    bytes[0] = 37u8
    bytes[1usize] += 5u8
}
fn start(mut bytes: [u8; 4]): usize { bytes[2usize] += 1u8; 1usize }
fn sum(read bytes: [u8]): usize { bytes[0] as usize + bytes[1usize] as usize }
extend Device implements Transfer {
    mut fn read_some(mut bytes: [u8]): usize throws Fault {
        stamp(bytes)
        self.seen = sum(read bytes)
        bytes.len()
    }
    mut fn write_some(read bytes: [u8]): usize throws Fault {
        self.seen += sum(bytes)
        self.seen
    }
}
fn main(): i32 {
    var device = Device(0usize)
    var bytes = [0u8; 4]
    match capture Device.(Transfer).read_some(mut device, bytes[start(bytes)..3usize]) {
        success(n) => {
            if n != 2usize || bytes[0] != 0u8 || bytes[1] != 37u8 || bytes[2] != 6u8 || bytes[3] != 0u8 {
                return 1
            }
        },
        failure(_) => { return 2 }
    }
    match capture Device.(Transfer).write_some(mut device, read bytes[1usize..3usize]) {
        success(n) => if n == 86usize { 42 } else { 3 },
        failure(_) => 4
    }
}
""")
            output = directory / "scoped-byte-slice-witness"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            path.write_text("""\
fn both(mut left: [u8], read right: [u8]): Unit { left[0] = right[0] }
fn main(): i32 {
    var bytes = [0u8, 42u8]
    both(bytes[0usize..1usize], bytes[1usize..2usize])
    bytes[0] as i32
}
""")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[ownership]: access or storage conflicts with a live exclusive loan" in rejected.stderr, rejected.stderr
            path.write_text("""\
fn write(mut bytes: [u8], index: usize): Unit { bytes[index] = 42u8 }
fn main(): i32 {
    var bytes = [0u8; 4]
    write(bytes[1usize..3usize], 2usize)
    bytes[3usize] as i32
}
""")
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], "trap")
            evidence["cases"].append({"name": "build-native-scoped-byte-slice-witness"})
        if selected("build-native-interface-read-receiver"):
            path = source("build-native-interface-read-receiver",
                          "copy type Packet { value: i32 }\n"
                          "copy type Other { value: i32 }\n"
                          "interface Score { fn score(bonus: i32): i32 }\n"
                          "extend Packet implements Score { fn score(bonus: i32): i32 { self.value + bonus } }\n"
                          "extend Other implements Score { fn score(bonus: i32): i32 { self.value * bonus } }\n"
                          "fn main(): i32 {\n"
                          "    let packet = Packet(20)\n"
                          "    Packet.(Score).score(read packet, 2) + Other.(Score).score(Other(10), 2)\n"
                          "}\n")
            output = directory / "interface-read-receiver"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            program = path.read_text()
            for old, new in (
                ("extend Other implements Score { fn score(bonus: i32): i32 { self.value * bonus } }\n", ""),
                ("read packet", "read Other(20)"),
            ):
                path.write_text(program.replace(old, new))
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert "error[type]:" in rejected.stderr, rejected.stderr
            path.write_text(program.replace("fn main()", "fn update(mut p: Packet): i32 { p.value = 20; 2 }\nfn main()")
                            .replace("let packet", "var packet")
                            .replace("score(read packet, 2)", "score(read packet, update(mut packet))"))
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[ownership]:" in rejected.stderr and "live read loan" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-interface-read-receiver"})
        if selected("build-native-scalar-read-receiver"):
            path = source("build-native-scalar-read-receiver",
                          "interface Score { fn score(bonus: i32): i32 }\n"
                          "extend i32 implements Score { fn score(bonus: i32): i32 { self + bonus } }\n"
                          "extend u32 implements Score { fn score(bonus: i32): i32 { self as i32 * bonus } }\n"
                          "fn change(mut value: i32): i32 { value = 20; 2 }\n"
                          "fn main(): i32 {\n"
                          "    var value = 20i32\n"
                          "    value.score(2) + (5u32 + 5u32).score(2)\n"
                          "}\n")
            output = directory / "scalar-read-receiver"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            program = path.read_text().replace("value.score(2)", "value.score(change(mut value))")
            path.write_text(program)
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[ownership]:" in rejected.stderr and "live read loan" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-scalar-read-receiver"})
        if selected("build-native-bare-read-interface"):
            path = source("build-native-bare-read-interface",
                          "copy type Packet { value: i32 }\n"
                          "copy type Other { value: i32 }\n"
                          "interface Score { fn score(bonus: i32): i32 }\n"
                          "extend Packet implements Score { fn score(bonus: i32): i32 { self.value + bonus } }\n"
                          "extend Other implements Score { fn score(bonus: i32): i32 { self.value * bonus } }\n"
                          "extend Other { fn score(bonus: i32): i32 { self.value - bonus } }\n"
                          "fn score(read left: Score, bonus: i32, read right: Score): i32 {\n"
                          "    left.score(bonus) - right.score(bonus)\n"
                          "}\n"
                          "fn main(): i32 {\n"
                          "    let packet = Packet(40)\n"
                          "    let other = Other(11)\n"
                          "    score(read packet, 2, other) - score(read other, 2, packet) + 2\n"
                          "}\n")
            output = directory / "bare-read-interface"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            program = path.read_text()
            for rejected in (
                program.replace("extend Other implements Score { fn score(bonus: i32): i32 { self.value * bonus } }\n", ""),
                program.split("fn main()", 1)[0].replace("left.score(bonus)", "left.value") + "fn main(): i32 { 0 }\n",
            ):
                path.write_text(rejected)
                for tool in (executable, native):
                    result = run([tool, "check", str(path)], 1)
                    assert "error[type]:" in result.stderr, result.stderr
            path.write_text(program.replace("fn main()", "fn change(mut p: Packet): i32 { p.value = 25; 2 }\nfn main()")
                            .replace("let packet", "var packet")
                            .replace("score(read packet, 2, other)", "score(read packet, change(mut packet), other)"))
            for tool in (executable, native):
                result = run([tool, "check", str(path)], 1)
                assert "error[ownership]:" in result.stderr and "live read loan" in result.stderr, result.stderr
            evidence["cases"].append({"name": "build-native-bare-read-interface"})
        if selected("build-native-receiver-borrow"):
            path = source("build-native-receiver-borrow",
                          "copy type Item { value: i32 }\n"
                          "copy type Wrapper { item: Item }\n"
                          "extend Wrapper {\n"
                          "    fn as_wrapper(): read Self from self { return read self; }\n"
                          "    fn as_item(): read Item from self { read self.item }\n"
                          "}\n"
                          "fn main(): i32 {\n"
                          "    let wrapper = Wrapper(Item(20))\n"
                          "    (wrapper.as_wrapper()).item.value + Wrapper(Item(22)).as_item().value\n"
                          "}\n")
            output = directory / "receiver-borrow"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            path.write_text(path.read_text().replace("read self.item", "read Item(7)"))
            for tool in (executable, native):
                result = run([tool, "check", str(path)], 1)
                assert "error[ownership]:" in result.stderr, result.stderr
            evidence["cases"].append({"name": "build-native-receiver-borrow"})
        if selected("build-native-byte-tail-product"):
            helpers = """\
type Buffer { bytes: [u8] }
extend Buffer { fn identity(): read Self from self { read self } }
fn length(buffer: Buffer): usize { buffer.identity().bytes.len() }
fn inspect(read buffer: Buffer): i32 { length(read buffer) as i32 + buffer.bytes[1] as i32 }
fn choose(read a: Buffer, read b: Buffer, flag: bool): usize {
    (if flag { read a } else { read b }).identity().bytes.len()
}
"""
            path = source("build-native-byte-tail-product", helpers + """\
fn wrap(read bytes: [u8]): read Buffer from bytes {
    let pointer = core.ptr.from_ref(bytes)
    let view = unsafe { core.mem.transmute<ptr<read Buffer>>(pointer) }
    unsafe { read *view }
}
fn main(): i32 {
    let data = b"~abc"
    let view = wrap(read data[1..])
    let empty = wrap(read data[4..])
    if choose(view, empty, true) != 3usize || choose(view, empty, false) != 0usize { return 1 }
    inspect(view)
}
""")
            output = directory / "byte-tail-product"
            run([executable, "build", str(path), "-o", str(output)], env=llvm_env)
            run([str(output)], 101)

            program = helpers + "fn main(): i32 { 0 }\n"
            path.write_text(program)
            artifact = directory / "byte-tail-product.ll"
            run([native, "build", str(path), "--emit", "llvm", "-o", str(artifact)], env=llvm_env)
            emitted = artifact.read_text()
            inspect = re.search(r"^define internal i32 (@[\w.]+)\(\{ ptr, i64 \} %p0\)", emitted, re.M)
            choose = re.search(r"^define internal i64 (@[\w.]+)\(\{ ptr, i64 \} %p0, "
                               r"\{ ptr, i64 \} %p1, i1 %p2\)", emitted, re.M)
            assert inspect and choose, emitted
            emitted = emitted.replace("define i32 @main()", "define internal i32 @byte_tail.original()", 1)
            artifact.write_text(emitted + f"""
@byte_tail.data = private constant [4 x i8] c"~abc"
define i32 @main() {{
entry:
  %data = getelementptr [4 x i8], ptr @byte_tail.data, i32 0, i32 1
  %end = getelementptr [4 x i8], ptr @byte_tail.data, i32 0, i32 4
  %view = insertvalue {{ ptr, i64 }} {{ ptr null, i64 3 }}, ptr %data, 0
  %empty = insertvalue {{ ptr, i64 }} zeroinitializer, ptr %end, 0
  %full_len = call i64 {choose[1]}({{ ptr, i64 }} %view, {{ ptr, i64 }} %empty, i1 true)
  %empty_len = call i64 {choose[1]}({{ ptr, i64 }} %view, {{ ptr, i64 }} %empty, i1 false)
  %full_ok = icmp eq i64 %full_len, 3
  %empty_ok = icmp eq i64 %empty_len, 0
  %valid = and i1 %full_ok, %empty_ok
  %byte = call i32 {inspect[1]}({{ ptr, i64 }} %view)
  %answer = select i1 %valid, i32 %byte, i32 1
  ret i32 %answer
}}
""")
            run([str(llvm / "clang++"), f"--ld-path={llvm / 'ld.lld'}", "-Wno-override-module",
                 "-O2", str(artifact), str(runtime), "-o", str(output)], env=llvm_env)
            run([str(output)], 101)
            for extra, phase in (
                ("fn consume(take buffer: Buffer): Unit { () }\n", "type"),
                ("type Other { bytes: [u8] }\nfn wrong(read other: Other): usize { length(read other) }\n", "type"),
                ("extend Buffer { fn escape(read other: Buffer): read Self from self { read other } }\n", "ownership"),
                ("fn leak(read buffer: Buffer): read [u8] from static { read buffer.bytes }\n", "region"),
            ):
                path.write_text(program + extra)
                for tool in (executable, native):
                    result = run([tool, "check", str(path)], 1)
                    assert f"error[{phase}]:" in result.stderr, result.stderr
            evidence["cases"].append({"name": "build-native-byte-tail-product"})
        if selected("build-native-byte-tail-conversion"):
            program = """\
type Buffer { bytes: [u8] }
fn wrap(read other: [u8], read bytes: [u8]): read Buffer from bytes {
    let fat = core.ptr.from_ref(read bytes[1..])
    let view = unsafe { core.mem.transmute<ptr<read Buffer>>(fat) }
    unsafe { read *view }
}
fn main(): i32 {
    let data = b"~abc"
    if wrap(b"wrong", read data[3..]).bytes.len() != 0usize { return 1 }
    let length = wrap(b"wrong", read data[..]).bytes.len()
    if length != 3usize { return 2 }
    wrap(b"wrong", read data[..]).bytes[0] as i32 + length as i32
}
"""
            path = source("build-native-byte-tail-conversion", program)
            output = directory / "byte-tail-conversion"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 100)
            for original, replacement, phase in (
                ("unsafe { core.mem.transmute<ptr<read Buffer>>(fat) }",
                 "core.mem.transmute<ptr<read Buffer>>(fat)", "unsafe"),
                ("unsafe { read *view }", "read *view", "unsafe"),
            ):
                path.write_text(program.replace(original, replacement))
                for tool in (executable, native):
                    result = run([tool, "check", str(path)], 1)
                    assert f"error[{phase}]:" in result.stderr, result.stderr
            path.write_text(program.replace("core.ptr.from_ref(read bytes[1..])", "core.ptr.from_ref(read other[1..])"))
            result = run([native, "check", str(path)], 1)
            assert "error[region]:" in result.stderr, result.stderr
            evidence["cases"].append({"name": "build-native-byte-tail-conversion"})
        if selected("package-native-bare-read-interface"):
            fixture = directory / "mounted-interface"
            app = fixture / "app"
            provider = fixture / "provider"
            (app / "src").mkdir(parents=True)
            (provider / "src").mkdir(parents=True)
            (app / "package.mettle").write_text(
                'name: "bound-app"\nversion: "0.1.0"\ndependencies { provider: "../provider" }\n')
            (provider / "package.mettle").write_text(
                'name: "provider"\nversion: "0.1.0"\nkind: "library"\nentry: "src/lib.mt"\n')
            (provider / "src" / "lib.mt").write_text(
                "pub module contracts\npub module records\npub import contracts.Score as Score\n"
                "pub fn combine(read left: Score, bonus: i32, read right: contracts.Score): i32 {\n"
                "    left.score(bonus) - right.score(bonus)\n"
                "}\n")
            (provider / "src" / "contracts.mt").write_text(
                "pub interface Score { fn score(bonus: i32): i32 }\n"
                "interface Hidden { fn score(bonus: i32): i32 }\n")
            (provider / "src" / "records.mt").write_text(
                "import super.contracts.Score as ProviderScore\n"
                "pub copy type Packet { pub value: i32 }\n"
                "extend Packet implements ProviderScore { fn score(bonus: i32): i32 { self.value + bonus } }\n")
            implementation = "extend Local implements Required { fn score(bonus: i32): i32 { self.value * bonus } }\n"
            program = ("import provider as path\nimport path.Score as Required\n"
                       "interface Score { fn score(bonus: i32): i32 }\n"
                       "copy type Local { value: i32 }\n"
                       "extend Local implements Score { fn score(bonus: i32): i32 { self.value - bonus } }\n"
                       + implementation +
                       "fn main(): i32 {\n"
                       "    let remote = path.records.Packet(40)\n"
                       "    let packet = Local(11)\n"
                       "    path.combine(read remote, 2, packet) - path.combine(read packet, 2, remote) + 2\n"
                       "}\n")
            entry = app / "src" / "main.mt"
            entry.write_text(program)
            output = directory / "mounted-interface-program"
            for tool in (executable, native):
                run([tool, "build", str(app), "--offline", "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            for text, phase, message in (
                (program.replace(implementation, ""), "type", r"(unsatisfied interface obligation|does not implement)"),
                (program + "fn hidden(read value: path.contracts.Hidden): i32 { 0 }\n", "name", r"(inaccessible|private)"),
                (program + "extend path.records.Packet implements Required { fn score(bonus: i32): i32 { bonus } }\n",
                 "type", r"orphan interface implementation"),
                (program + "extend Local implements path.contracts.Score { fn score(bonus: i32): i32 { bonus } }\n",
                 "type", r"overlapping (interface )?implementation"),
            ):
                entry.write_text(text)
                for tool in (executable, native):
                    result = run([tool, "check", str(app), "--offline"], 1)
                    assert re.search(rf"error\[{phase}\]:.*{message}", result.stderr), result.stderr
            evidence["cases"].append({"name": "package-native-bare-read-interface"})
        if selected("package-native-interface-receiver-borrow"):
            fixture = directory / "mounted-interface-borrow"
            app = fixture / "app"
            provider = fixture / "provider"
            (app / "src").mkdir(parents=True)
            (provider / "src").mkdir(parents=True)
            (app / "package.mettle").write_text(
                'name: "borrow-app"\nversion: "0.1.0"\ndependencies { provider: "../provider" }\n')
            (provider / "package.mettle").write_text(
                'name: "provider"\nversion: "0.1.0"\nkind: "library"\nentry: "src/lib.mt"\n')
            (provider / "src" / "lib.mt").write_text(
                "pub module contracts\npub module records\npub import contracts.ItemView as ItemView\n"
                "pub fn difference(read left: ItemView, read right: contracts.ItemView): i32 {\n"
                "    (left.as_item()).value - right.as_item().value\n"
                "}\n")
            (provider / "src" / "contracts.mt").write_text(
                "import super.records.Item as Payload\n"
                "pub interface ItemView { fn as_item(): read Payload from self }\n")
            (provider / "src" / "records.mt").write_text(
                "import super.contracts.ItemView\n"
                "pub copy type Item { pub value: i32 }\n"
                "pub copy type Remote { pub item: Item }\n"
                "extend Remote implements ItemView { fn as_item(): read Item from self { read self.item } }\n")
            program = ("import provider as path\nimport path.ItemView as Required\n"
                       "import path.records.Item as Payload\n"
                       "copy type Item { value: i32 }\n"
                       "copy type Local { item: Payload }\n"
                       "extend Local { fn as_item(): i32 { 99 } }\n"
                       "extend Local implements Required { fn as_item(): read Payload from self { read self.item } }\n"
                       "fn main(): i32 {\n"
                       "    let remote = path.records.Remote(Payload(33))\n"
                       "    let packet = Local(Payload(12))\n"
                       "    path.difference(read remote, packet) - path.difference(read packet, remote)\n"
                       "}\n")
            entry = app / "src" / "main.mt"
            entry.write_text(program)
            output = directory / "mounted-interface-borrow-program"
            for tool in (executable, native):
                run([tool, "build", str(app), "--offline", "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            for text, phase in (
                (program.replace("Local { item: Payload }", "Local { item: Item }")
                        .replace("Local(Payload(12))", "Local(Item(12))")
                        .replace("read Payload from self", "read Item from self"), "type"),
                (program.replace("read self.item", "read Payload(7)"), "ownership"),
            ):
                entry.write_text(text)
                for tool in (executable, native):
                    result = run([tool, "check", str(app), "--offline"], 1)
                    assert f"error[{phase}]:" in result.stderr, result.stderr
            evidence["cases"].append({"name": "package-native-interface-receiver-borrow"})
        if selected("package-native-interface-byte-tail"):
            app = directory / "byte-interface-app"
            provider = directory / "byte-interface-provider"
            for package in (app, provider):
                (package / "src").mkdir(parents=True)
            (app / "package.mettle").write_text(
                'name: "byte-app"\nversion: "0.1.0"\ndependencies { provider: "../byte-interface-provider" }\n')
            (provider / "package.mettle").write_text(
                'name: "provider"\nversion: "0.1.0"\nkind: "library"\nentry: "src/lib.mt"\n')
            (provider / "src" / "lib.mt").write_text("""\
pub module contracts
pub module records
pub import contracts.PathInput as PathInput
pub fn count(read source: PathInput): usize { source.as_path().bytes.len() }
pub fn first(read source: contracts.PathInput): u8 { source.as_path().bytes[0] }
""")
            (provider / "src" / "contracts.mt").write_text("""\
import super.records.Path as Payload
pub interface PathInput { fn as_path(): read Payload from self }
""")
            (provider / "src" / "records.mt").write_text("""\
import super.contracts.PathInput
pub type Path { pub bytes: [u8] }
pub fn path_unchecked(read bytes: [u8]): read Path from bytes {
    let fat = core.ptr.from_ref(bytes)
    let view = unsafe { core.mem.transmute<ptr<read Path>>(fat) }
    unsafe { read *view }
}
extend Path {
    pub fn as_bytes(): read [u8] from self { read self.bytes }
}
extend Path implements PathInput {
    fn as_path(): read Path from self { path_unchecked(self.as_bytes()) }
}
""")
            program = """\
import provider as path
import path.PathInput as Required
import path.records.Path as Payload
pub type Path { pub bytes: [u8] }
copy type Local { bytes: read [u8] from static }
extend Local { fn as_path(): i32 { 99 } }
extend Local implements Required {
    fn as_path(): read Payload from self { path.records.path_unchecked(self.bytes) }
}
fn main(): i32 {
    let data = b"~abc"
    let packet = Local(b"XY")
    if path.count(path.records.path_unchecked(read data[4..])) != 0usize { return 1 }
    if path.count(path.records.path_unchecked(read data[1..])) != 3usize { return 2 }
    if path.records.path_unchecked(b"abc").as_bytes().len() != 3usize { return 3 }
    if path.records.path_unchecked(b"abc").as_bytes()[0] != 97u8 { return 4 }
    path.first(path.records.path_unchecked(read data[1..])) as i32 - path.first(packet) as i32 + path.count(packet) as i32
}
"""
            entry = app / "src" / "main.mt"
            entry.write_text(program)
            output = directory / "mounted-byte-interface-program"
            for tool in (executable, native):
                run([tool, "build", str(app), "--offline", "-o", str(output)], env=llvm_env)
                run([str(output)], 11)
            entry.write_text(program.replace("read Payload from self", "read Path from self"))
            for tool in (executable, native):
                result = run([tool, "check", str(app), "--offline"], 1)
                assert "error[type]:" in result.stderr, result.stderr
            entry.write_text(program)
            records = provider / "src" / "records.mt"
            provider_program = records.read_text()
            for definition in (
                "fn wrong(read other: Path): read Path from self { path_unchecked(other.as_bytes()) }",
                "fn wrong(read other: Path): read [u8] from self { read other.bytes }",
            ):
                records.write_text(provider_program + f"extend Path {{ {definition} }}\n")
                for tool in (executable, native):
                    result = run([tool, "check", str(app), "--offline"], 1)
                    assert "error[ownership]:" in result.stderr, result.stderr
            records.write_text(provider_program + """\
fn leak(read input: Path): read [u8] from static { read input.as_bytes() }
""")
            for tool in (executable, native):
                result = run([tool, "check", str(app), "--offline"], 1)
                assert "error[region]:" in result.stderr, result.stderr
            records.write_text(provider_program + """\
fn stored(read input: Path): u8 {
    let bytes = input.as_bytes()[1..]
    bytes[0]
}
""")
            result = run([native, "check", str(app), "--offline"], 1)
            assert "error[feature]:" in result.stderr, result.stderr
            evidence["cases"].append({"name": "package-native-interface-byte-tail"})
        if selected("package-native-generic-product-layout"):
            app = directory / "generic-layout-app"
            provider = directory / "generic-layout-provider"
            for package in (app, provider):
                (package / "src").mkdir(parents=True)
            (app / "package.mettle").write_text(
                'name: "generic-layout-app"\nversion: "0.1.0"\ndependencies { provider: "../generic-layout-provider" }\n')
            (provider / "package.mettle").write_text(
                'name: "provider"\nversion: "0.1.0"\nkind: "library"\nentry: "src/lib.mt"\n')
            (provider / "src" / "lib.mt").write_text("pub module records\n")
            (provider / "src" / "records.mt").write_text("""\
copy type Size { count: usize }
pub type Storage<T, U = Size> { ptr: ptr<mut T>; tag: u8; last: U; drop {} }
pub type Bundle<T> { tag: u8; payload: Storage<T> }
""")
            (app / "src" / "main.mt").write_text("""\
import provider.records.{ Bundle, Storage }
copy type Size { count: u8 }
fn main(): i32 {
    if core.mem.size_of<Storage<u8>>() != 24usize { return 1 }
    if core.mem.size_of<Storage<u8, Size>>() != 16usize { return 2 }
    if core.mem.size_of<Bundle<u8>>() != 32usize { return 3 }
    if core.mem.align_of<Bundle<u8>>() != 8usize { return 4 }
    0
}
""")
            output = directory / "mounted-generic-layout-program"
            for tool in (executable, native):
                run([tool, "build", str(app), "--offline", "-o", str(output)], env=llvm_env)
                run([str(output)])
            evidence["cases"].append({"name": "package-native-generic-product-layout"})
        if selected("build-native-static-interface-bound"):
            contract = """\
copy type Stamp { pub code: i32 }
interface Keyed: Static { static fn stamp(): Stamp }
extend i32 implements Keyed { static fn stamp(): Stamp { Stamp(42) } }
fn main(): i32 { i32.(Keyed).stamp().code }
"""
            path = source("build-native-static-interface-bound", contract)
            output = directory / "static-interface-bound"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            path.write_text("interface Static {}\n" + contract)
            rejected = run([native, "check", str(path)], 1)
            assert "native nominal superinterface bounds are not supported yet" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-static-interface-bound"})
        if selected("build-native-interface-fallback"):
            ordinary = "extend i32 implements First { static fn value(n: i32): i32 { n + 2 } }\n"
            fallback = "extend i32 implements First { static fn value(n: i32): i32 { n + 1 } }\n"
            path = source("build-native-interface-fallback",
                          "interface First { static fn value(n: i32): i32 }\n"
                          "interface Second { static fn value(n: i32): i32 }\n"
                          "@fallback\n" + fallback + ordinary +
                          "@fallback\nextend i32 implements Second { static fn value(n: i32): i32 { n + 3 } }\n"
                          "fn main(): i32 { let i32 = 18; i32.(First).value(i32) + i32.(Second).value(19) }\n")
            output = directory / "interface-dispatch"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            path.write_text(path.read_text() + "@fallback\n" + fallback)
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert f"{path}:10:1: error[type]: overlapping" in rejected.stderr, rejected.stderr
            path.write_text(
                "interface Convert<T, U> { static fn apply(n: i32): U }\n"
                "@fallback\nextend i32 implements Convert<bool, i32> { static fn apply(n: Self): Self { n + 1 } }\n"
                "extend i32 implements Convert<bool, i32> { static fn apply(n: i32): i32 { n + 2 } }\n"
                "@fallback\nextend i32 implements Convert<i32, bool> { static fn apply(n: Self): bool { n == 0 } }\n"
                "fn main(): i32 {\n"
                "    if i32.(Convert<i32, bool>).apply(0) { i32.(Convert<bool, i32>).apply(40) } else { 0 }\n"
                "}\n")
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            evidence["cases"].append({"name": "build-native-interface-fallback"})
        if selected("build-native-associated-types"):
            path = source("build-native-associated-types",
                          "interface Pick<T> { static fn make(): Self.Output; type Output }\n"
                          "@fallback\nextend i32 implements Pick<bool> { static fn make(): Self.Output { 1 }; type Output = bool }\n"
                          "extend i32 implements Pick<bool> { type Output = i32; static fn make(): Self.Output { 7 } }\n"
                          "@fallback\nextend i32 implements Pick<i32> { type Output = bool; static fn make(): bool { true } }\n"
                          "fn keep(value: i32.(Pick<bool>).Output): i32.(Pick<bool>).Output { value }\n"
                          "fn main(): i32 {\n"
                          "    let n: i32.(Pick<bool>).Output = i32.(Pick<bool>).make()\n"
                          "    if i32.(Pick<i32>).make() { keep(n) } else { 0 }\n"
                          "}\n")
            output = directory / "native-associated-types"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 7)
            evidence["cases"].append({"name": "build-native-associated-types"})
        if selected("build-native-nominal-witness-arguments"):
            path = source("build-native-nominal-witness-arguments", """\
module contracts
import contracts.Scale
copy type Measure { value: i32 }
copy type Count { value: i32 }
extend i32 implements Scale<Measure> {
    type Output = Measure
    fn scale(read rhs: Measure): Measure { Measure(self * rhs.value) }
}
extend i32 implements Scale<Count> {
    type Output = Count
    fn scale(read rhs: Count): Self.Output { Count(self + rhs.value) }
}
fn main(): i32 {
    let m = Measure(10)
    let n = Count(9)
    i32.(Scale<Measure>).scale(3, read m).value + i32.(Scale<Count>).scale(3, read n).value
}
""")
            (path.parent / "contracts.mt").write_text(
                "pub interface Scale<Rhs = Self> { type Output; fn scale(read rhs: Rhs): Self.Output }\n")
            output = directory / "native-nominal-witness-arguments"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            path.write_text(path.read_text().replace("read rhs: Count", "read rhs: Measure"))
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert f"{path}:11:5: error[type]:" in rejected.stderr and "does not match" in rejected.stderr, rejected.stderr
            library = directory / "nominal-witness-library"
            for root in ("core", "std"):
                (library / root).mkdir(parents=True, exist_ok=True)
            (library / "core" / "module.mt").write_text(
                "pub interface Scale<Rhs> { type Output; fn scale(read rhs: Rhs): Self.Output }\n")
            (library / "std" / "module.mt").write_text(path.read_text().split("extend i32 implements Scale<Count>")[0]
                .replace("module contracts\nimport contracts.Scale", "import core.Scale")
                .replace("copy type Measure", "pub copy type Measure") +
                "pub fn answer(): i32 { let rhs = Measure(14); i32.(Scale<Measure>).scale(3, read rhs).value }\n")
            path.write_text("fn main(): i32 { std.answer() }\n")
            for tool in (executable, native):
                run([tool, "build", str(path), "--library-dir", str(library), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            path.write_text("""\
import core.Scale
import std.Measure
extend i32 implements Scale<Measure> {
    type Output = i32
    fn scale(read rhs: Measure): i32 { self }
}
fn main(): i32 { 0 }
""")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path), "--library-dir", str(library)], 1)
                assert "error[type]:" in rejected.stderr and "orphan interface implementation" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-nominal-witness-arguments"})
        if selected("build-native-readonly-region-family"):
            contract = """\
interface ItemType { type Item }
copy type Result { value: i32 }
extend Result implements ItemType { type Item = i32 }
interface Make {
    type Value<region r>: ItemType<Item = i32>
    fn make<region r>(receiver read self: Self from r): Self.Value<region r>
}
copy type Number { value: i32 }
extend Number implements Make {
    type Value<region source> = Result
    fn make<region origin>(receiver read self: Self from origin): Result { Result(self.value + 2) }
}
fn main(): i32 {
    let number = Number(40)
    Number.(Make).make(read number).value
}
"""
            path = source("build-native-readonly-region-family", contract)
            output = directory / "native-readonly-region-family"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            path.write_text(contract.replace("type Item = i32", "type Item = bool"))
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[type]:" in rejected.stderr and "associated" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-readonly-region-family"})
        if selected("build-native-unsafe"):
            helper = ("unsafe fn value(): i32 { 42 }\n"
                      "unsafe fn forward(): i32 { value() }\n")
            path = source("build-native-unsafe", helper +
                          "fn main(): i32 { unsafe { let _ = unsafe { forward() }; forward() } }\n")
            output = directory / "native-unsafe"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            for body, column in (
                ("{ let _ = unsafe { value() }; value() }", 46),
                ("{ if false { value() } else { 42 } }", 29),
            ):
                path.write_text(helper + "fn main(): i32 " + body + "\n")
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert f"{path}:3:{column}: error[unsafe]: operation requires an unsafe block or unsafe function" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-unsafe"})
        if selected("build-native-inline-assembly"):
            assembly_program = """\
macro zero { () => { 0u32 }; }
fn main(): i32 {
    let needle = 0x21212121u32
    var matching = 0x21002100u32
    var matches = zero!()
    let lanes = 0x21802100u32
    var empty = 0u32
    var space = zero!()
    var vacant = 0i32
    let wide_needle = 0x21212121212121212121212121212121u128
    var wide = 0x21212121212121212121212121212100u128
    var wide_mask = 0u32
    unsafe {
        asm!("pcmpeqb {matching:x}, {needle:x}",
             matching = inout(xmm_reg) matching, needle = in(xmm_reg) needle,
             options(pure, nomem, nostack, preserves_flags))
        asm!("pmovmskb {matches:e}, {matching:x}",
             matching = in(xmm_reg) matching, matches = lateout(reg) matches,
             options(pure, nomem, nostack, preserves_flags))
        asm!("pmovmskb {space:e}, {lanes:x}",
             "pcmpeqb {matching:x}, {needle:x}",
             "pcmpeqb {empty:x}, {lanes:x}",
             "pmovmskb {vacant:e}, {empty:x}",
             lanes = in(xmm_reg) lanes, matching = inout(xmm_reg) matching,
             space = lateout(reg) space, needle = in(xmm_reg) needle,
             empty = inout(xmm_reg) empty, vacant = lateout(reg) vacant,
             options(pure, nomem, nostack, preserves_flags))
        asm!("pcmpeqb {wide:x}, {wide_needle:x}",
             "pmovmskb {wide_mask:e}, {wide:x}",
             wide = inout(xmm_reg) wide, wide_needle = in(xmm_reg) wide_needle,
             wide_mask = lateout(reg) wide_mask, options(pure, nomem, nostack, preserves_flags))
    }
    if matches & 15u32 == 10u32 && space & 15u32 == 4u32 &&
       vacant & 15i32 == 1i32 && matching == 0u32 && empty == 255u32 &&
       wide_mask == 65534u32 && wide == 0xffffffffffffffffffffffffffffff00u128 { 42 } else { 1 }
}
"""
            path = source("build-native-inline-assembly", assembly_program)
            output = directory / "native-inline-assembly"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            for invalid, diagnostic in (
                (assembly_program.replace("unsafe {", "{"), "error[unsafe]: operation requires an unsafe block or unsafe function"),
                (assembly_program.replace("var matches", "let matches"), "error[type]: assembly output requires a writable local"),
                (assembly_program.replace("pure, nomem", "pure"), "error[type]: pure assembly requires nomem or readonly"),
                (assembly_program.replace("{needle:x}", "{needle:e}"), "error[feature]: unsupported native assembly register modifier"),
                (assembly_program.replace("vacant = lateout(reg) vacant", "vacant = lateout(reg) space"),
                 "error[type]: assembly outputs require distinct local destinations"),
                (assembly_program.replace("{wide:x}", "{wide:e}").replace("wide = inout(xmm_reg)", "wide = inout(reg)"),
                 "error[feature]: operand type is not supported by the native assembly register class"),
            ):
                path.write_text(invalid)
                rejected = run([native, "check", str(path)], 1)
                assert diagnostic in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-inline-assembly"})
        if selected("build-native-caller-location"):
            record = "copy type Site { file: read [u8] from static; line: u64; column: u64 }\n"
            intrinsic = "core.intrinsics.caller_location<Site>()"
            path = directory / "build-native-caller-location.mt"
            output = directory / "native-caller-location"
            file_length = len(os.fsencode(path.resolve()))
            call = "    let location = /* \u00e9 */ forward()\n"
            cases = (
                record + f"@track_caller\nfn site(): Site {{ {intrinsic} }}\n"
                "@track_caller\nfn forward(): Site { site() }\n"
                "fn main(): i32 {\n"
                + call +
                f"    if location.line == 7 && location.column == {call.index('forward') + 1} && "
                f"location.file.len() == {file_length} {{ 42 }} else {{ 1 }}\n"
                "}\n",
                record + f"@track_caller\nfn site(): u64 {{ {intrinsic}.column }}\n"
                "macro here { ($callee:ident) => { $callee() }; }\n"
                "fn main(): i32 { if here!(site) == 21 { 42 } else { 1 } }\n",
                record + f"@track_caller\nfn main(): i32 {{ let site = {intrinsic}; "
                "if site.line == 3 && site.column == 1 { 42 } else { 1 } }\n",
                record + 'extern "C" { fn _exit(status: i32): Never }\n'
                f"@track_caller\nfn stop(): Never {{ let site = {intrinsic}; "
                "_exit(if site.line == 7 && site.column == 18 { 42 } else { 1 }) }\n"
                "@track_caller\nfn relay(): Never { stop() }\n"
                "fn main(): i32 { relay() }\n",
                record + f"@track_caller\nfn unused(): Site {{ {intrinsic} }}\n"
                "fn main(): i32 { 42 }\n",
            )
            for text in cases:
                path.write_bytes(text.encode("utf-8").replace(b"\n", b"\r\n"))
                for tool in (executable, native):
                    run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            for text in (
                record + f"macro here {{ () => {{ {intrinsic}.line }}; }}\n"
                "fn main(): i32 { let core = 0; here!() as i32 }\n",
                record + f"macro helpers {{ () => {{ fn site(): u64 {{ {intrinsic}.line }} }}; }}\n"
                "helpers!{}\nfn main(): i32 { site() as i32 }\n",
            ):
                path.write_text(text)
                for tool in (executable, native):
                    run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                    run([str(output)], 3)
            for text, diagnostic in (
                ("@track_caller(oops)\nfn main(): i32 { 0 }\n",
                 ":1:1: error[attribute]: track_caller accepts no arguments"),
                ("@track_caller\n@track_caller\nfn main(): i32 { 0 }\n",
                 ":2:1: error[attribute]: duplicate singleton attribute 'track_caller'"),
                ("fn main(): i32 { core.intrinsics.caller_location<i32>() }\n",
                 ":1:18: error[type]: invalid primitive operation or operand types"),
                ("fn main(): i32 { core.intrinsics.caller_location() }\n",
                 ":1:18: error[type]: invalid primitive operation or operand types"),
                ("fn main(): i32 { core.intrinsics.caller_location<region static>() }\n",
                 ":1:18: error[type]: primitive operation requires one type argument"),
                ("@track_caller\nasync fn f(): i32 { 0 }\nfn main(): i32 { 0 }\n",
                 ":1:1: error[feature]: track_caller requires a synchronous native function"),
                ('extern "C" { @track_caller fn abs(n: i32): i32 }\nfn main(): i32 { 0 }\n',
                 ":1:14: error[feature]: track_caller requires a synchronous native function"),
            ):
                path.write_text(text)
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert f"{path}{diagnostic}" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-caller-location"})
        if selected("build-native-c-import"):
            imports = ('extern "C" {\n'
                       '    unsafe fn mettle_c_probe(a: i8, b: i16, c: u8, d: u16, flag: bool, n: isize, unit: Unit): i8\n'
                       '    fn abs(value: i32): i32\n'
                       '}\n')
            call = "mettle_c_probe(-7, -300, 240, 45000, true, -5000000000, ())"
            path = source("build-native-c-import", imports +
                          f"fn main(): i32 {{ abs(unsafe {{ {call} }} as i32) }}\n")
            c_source = directory / "native-c-import.c"
            c_source.write_text(
                "#include <stdint.h>\n#include <stdbool.h>\n"
                "int8_t mettle_c_probe(int8_t a, int16_t b, uint8_t c, uint16_t d, bool flag, intptr_t n) {\n"
                "    return a == -7 && b == -300 && c == 240 && d == 45000 && flag && n == -5000000000LL ? -42 : -1;\n"
                "}\n")
            c_object = directory / "native-c-import-c.o"
            obj = directory / "native-c-import.o"
            ir = directory / "native-c-import.ll"
            output = directory / "native-c-import"
            run([str(llvm / "clang"), "-c", str(c_source), "-o", str(c_object)], env=llvm_env)
            for tool in (executable, native):
                run([tool, "build", str(path), "--emit", "llvm", "-o", str(ir)], env=llvm_env)
                text = ir.read_text()
                assert "declare signext i8 @mettle_c_probe(i8 signext, i16 signext, i8 zeroext, i16 zeroext, i1 zeroext, i64)" in text, text
                assert "call signext i8 @mettle_c_probe(i8 signext " in text, text
                run([tool, "build", str(path), "--emit", "object", "-o", str(obj)], env=llvm_env)
                run([str(llvm / "clang++"), f"--ld-path={llvm / 'ld.lld'}",
                     str(obj), str(c_object), runtime, "-pthread", "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            path.write_text(imports + f"fn main(): i32 {{ {call} as i32 }}\n")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert f"{path}:5:18: error[unsafe]: operation requires an unsafe block or unsafe function" in rejected.stderr, rejected.stderr
            for declaration in (
                'extern "C" { unsafe fn f(x: ptr<read [u8]>): i32 }',
                'extern "C" { @link_name("abs") fn f(x: i32): i32 }',
            ):
                path.write_text(declaration + "\nfn main(): i32 { 0 }\n")
                rejected = run([native, "check", str(path)], 1)
                assert "error[feature]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-c-import"})
        if selected("build-native-c-variadic-import"):
            imports = ('@cfg(target_os = "linux")\n'
                       'extern "C" { fn mettle_c_variadic_probe(count: i32, ...): i32 }\n')
            call = "mettle_c_variadic_probe(5, -7i8, 45000u16, true, -5000000000i64, core.ptr.null<i32>())"
            program = imports + f"fn main(): i32 {{ unsafe {{ mettle_c_variadic_probe(0) + {call} }} }}\n"
            path = source("build-native-c-variadic-import", program)
            c_source = directory / "native-c-variadic.c"
            c_source.write_text(
                "#include <stdarg.h>\n#include <stdint.h>\n"
                "int mettle_c_variadic_probe(int count, ...) {\n"
                "    if (!count) return 2;\n"
                "    va_list args;\n"
                "    va_start(args, count);\n"
                "    int signed_value = va_arg(args, int) == -7;\n"
                "    int unsigned_value = va_arg(args, int) == 45000;\n"
                "    int flag = va_arg(args, int) == 1;\n"
                "    int wide = va_arg(args, int64_t) == -5000000000LL;\n"
                "    int pointer = va_arg(args, const int32_t *) == 0;\n"
                "    va_end(args);\n"
                "    return count == 5 && signed_value && unsigned_value && flag && wide && pointer ? 40 : 0;\n"
                "}\n")
            c_object = directory / "native-c-variadic-c.o"
            obj = directory / "native-c-variadic.o"
            output = directory / "native-c-variadic"
            run([str(llvm / "clang"), "-c", str(c_source), "-o", str(c_object)], env=llvm_env)
            for tool in (executable, native):
                run([tool, "build", str(path), "--emit", "object", "-o", str(obj)], env=llvm_env)
                run([str(llvm / "clang++"), f"--ld-path={llvm / 'ld.lld'}",
                     str(obj), str(c_object), runtime, "-pthread", "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
                for body, phase in ((call, "unsafe"), ("unsafe { mettle_c_variadic_probe() }", "type")):
                    path.write_text(imports + f"fn main(): i32 {{ {body} }}\n")
                    rejected = run([tool, "check", str(path)], 1)
                    assert f"error[{phase}]" in rejected.stderr, rejected.stderr
                path.write_text(program)
            evidence["cases"].append({"name": "build-native-c-variadic-import"})
        if selected("build-native-thin-pointer-abi"):
            imports = ('extern "C" {\n'
                       '    unsafe fn probe_get(live: bool): ptr<mut i32>\n'
                       '    unsafe fn probe_consume(value: ptr<mut i32>, null: ptr<mut i32>): i32\n'
                       '}\n')
            relay = ('fn relay(value: ptr<mut i32>, other: ptr<mut i32>, first: bool): ptr<mut i32> {\n'
                     '    if first { value } else { other }\n'
                     '}\n')
            path = source("build-native-thin-pointer-abi", imports + relay +
                          'fn main(): i32 {\n'
                          '    unsafe {\n'
                          '        let live: ptr<mut i32> = probe_get(true)\n'
                          '        let empty = probe_get(false)\n'
                          '        probe_consume(relay(live, empty, true), relay(live, empty, false))\n'
                          '    }\n'
                          '}\n')
            c_source = directory / "native-thin-pointer.c"
            c_source.write_text(
                "#include <stdint.h>\n#include <stdbool.h>\n"
                "static int32_t value = 42;\n"
                "int32_t *probe_get(bool live) { return live ? &value : 0; }\n"
                "int32_t probe_consume(int32_t *p, int32_t *empty) { return p == &value && !empty ? *p : 1; }\n")
            c_object = directory / "native-thin-pointer-c.o"
            obj = directory / "native-thin-pointer.o"
            ir = directory / "native-thin-pointer.ll"
            output = directory / "native-thin-pointer"
            run([str(llvm / "clang"), "-c", str(c_source), "-o", str(c_object)], env=llvm_env)
            for tool in (executable, native):
                run([tool, "build", str(path), "--emit", "llvm", "-o", str(ir)], env=llvm_env)
                text = ir.read_text()
                assert "declare ptr @probe_get(i1 zeroext)" in text, text
                assert "declare i32 @probe_consume(ptr, ptr)" in text, text
                assert "call ptr @probe_get(i1 zeroext " in text, text
                assert "call i32 @probe_consume(ptr " in text, text
                run([tool, "build", str(path), "--emit", "object", "-o", str(obj)], env=llvm_env)
                run([str(llvm / "clang++"), f"--ld-path={llvm / 'ld.lld'}",
                     str(obj), str(c_object), runtime, "-pthread", "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            for found in ("ptr<mut i32>", "ptr<read u32>"):
                path.write_text(f'fn read_only(p: ptr<read i32>): Unit {{}}\n'
                                f'fn wrong(p: {found}): Unit {{ read_only(p) }}\n'
                                'fn main(): i32 { 0 }\n')
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert re.search(r":2:\d+: error\[type\]", rejected.stderr), rejected.stderr
            path.write_text(imports + 'fn main(): i32 { let _ = probe_get(true); 0 }\n')
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert f"{path}:5:26: error[unsafe]: operation requires an unsafe block or unsafe function" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-thin-pointer-abi"})
        if selected("build-native-dependent-copy-pointer-product"):
            program = """\
copy type Handle<T: unsized> { pointer: ptr<mut T> }
fn wrap<T: unsized>(p: ptr<mut T>): Handle<T> { Handle(p) }
fn forward<T: unsized>(p: Handle<T>): Handle<T> { p }
fn thin(p: Handle<u8>): Handle<u8> { forward<u8>(p) }
fn wide(mut bytes: [u8]): i32 {
    let raw = (mut bytes) as ptr<mut [u8]>
    let wrapped: Handle<[u8]> = wrap<[u8]>(raw)
    let forwarded = forward<[u8]>(wrapped)
    let view = unsafe { read *forwarded.pointer }
    if view.len() == 2usize { view[0usize] as i32 + view[1usize] as i32 } else { 1 }
}
fn main(): i32 {
    var bytes = [20u8, 22u8]
    wide(mut bytes)
}
"""
            path = source("build-native-dependent-copy-pointer-product", program)
            output = directory / "dependent-copy-pointer-product"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            path.write_text(program + """\
copy type Other<T: unsized> { pointer: ptr<mut T> }
fn reject(p: Other<[u8]>): Handle<[u8]> { forward<[u8]>(p) }
""")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[type]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-dependent-copy-pointer-product"})
        if selected("build-native-scalar-pointer-ops"):
            path = source("build-native-scalar-pointer-ops",
                          'extern "C" {\n'
                          '    unsafe fn probe_storage(): ptr<mut u8>\n'
                          '    unsafe fn probe_flag(): ptr<read u8>\n'
                          '    unsafe fn probe_wide(): ptr<read u8>\n'
                          '}\n'
                          'fn as_word(p: ptr<mut u8>): ptr<mut u32> { p.cast<u32>() }\n'
                          'unsafe fn load_word(p: ptr<mut u8>, byte: usize, word: usize): u32 {\n'
                          '    as_word(p.add(byte)).add(word).read_unaligned()\n'
                          '}\n'
                          'unsafe fn load_flag(p: ptr<read u8>, index: usize): bool {\n'
                          '    p.cast<bool>().add(index).read_unaligned()\n'
                          '}\n'
                          'fn main(): i32 {\n'
                          '    unsafe {\n'
                          '        let p = probe_storage();\n'
                          '        let empty = core.ptr.null_mut<u8>();\n'
                          '        let wide = probe_wide().add(1).cast<u128>().read_unaligned();\n'
                          '        if load_word(p, 1, 1) == 42 && load_flag(probe_flag(), 1) &&\n'
                          '            p != empty && empty == core.ptr.null_mut<u8>() &&\n'
                          '            probe_flag() != core.ptr.null<u8>() &&\n'
                          '            wide == 0x8000000000000000000000000000002au128 { 42 } else { 1 }\n'
                          '    }\n'
                          '}\n')
            c_source = directory / "scalar-pointer-ops.c"
            c_source.write_text(
                "#include <stdint.h>\n#include <string.h>\n"
                "static _Alignas(16) unsigned char bytes[16];\n"
                "unsigned char *probe_storage(void) {\n"
                "    uint32_t word = 42;\n"
                "    memcpy(bytes + 5, &word, sizeof word);\n"
                "    return bytes;\n"
                "}\n"
                "const unsigned char *probe_flag(void) {\n"
                "    static const unsigned char flags[] = {0, 1};\n"
                "    return flags;\n"
                "}\n"
                "const unsigned char *probe_wide(void) {\n"
                "    static const _Alignas(16) unsigned char wide[17] = {[1] = 42, [16] = 128};\n"
                "    return wide;\n"
                "}\n")
            c_object = directory / "scalar-pointer-ops-c.o"
            ir = directory / "scalar-pointer-ops.ll"
            output = directory / "scalar-pointer-ops"
            run([str(llvm / "clang"), "-c", str(c_source), "-o", str(c_object)], env=llvm_env)
            for tool in (executable, native):
                run([tool, "build", str(path), "--emit", "llvm", "-o", str(ir)], env=llvm_env)
                text = ir.read_text()
                for scalar in ("i8", "i32"):
                    assert f"getelementptr inbounds {scalar}, ptr" in text, text
                for scalar in ("i32", "i128"):
                    assert re.search(rf"load {scalar}, ptr [^\n]+, align 1\b", text), text
                if tool == native:
                    assert not re.search(r"\b(?:ptrtoint|inttoptr)\b", text), text
                    assert re.search(r"icmp ne ptr [^\n]+, null\b", text), text
                run([str(llvm / "clang++"), f"--ld-path={llvm / 'ld.lld'}", "-Wno-override-module",
                     str(ir), str(c_object), runtime, "-pthread", "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            for phase, declaration in (
                ("unsafe", "fn bad(p: ptr<read u8>): ptr<read u8> { p.add(1) }"),
                ("unsafe", "fn bad(p: ptr<mut u32>): u32 { p.read_unaligned() }"),
                ("type", "unsafe fn bad(p: ptr<read u8>, i: i32): ptr<read u8> { p.add(i) }"),
                ("type", "fn bad(p: ptr<read u8>): ptr<mut u32> { p.cast<u32>() }"),
                ("type", "unsafe fn bad(p: ptr<read u8>): u32 { p.read_unaligned() }"),
                ("type", "unsafe fn bad(p: ptr<read u8>): u8 { p.read_unaligned(0) }"),
                ("type", "fn bad(p: ptr<mut u8>): bool { p == core.ptr.null_mut<u32>() }"),
            ):
                path.write_text(declaration + "\nfn main(): i32 { 0 }\n")
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert f"error[{phase}]" in rejected.stderr, rejected.stderr
            for declaration in (
                "fn bad(p: ptr<read u8>): ptr<read Unit> { p.cast<Unit>() }",
                "fn bad(p: ptr<read u32>): ptr<read u8> { p.cast<read u8>() }",
                "unsafe fn bad(p: ptr<read Unit>): Unit { p.read_unaligned() }",
                "unsafe fn bad(p: ptr<read u8>): u8 { *p }",
            ):
                path.write_text(declaration + "\nfn main(): i32 { 0 }\n")
                rejected = run([native, "check", str(path)], 1)
                assert "error[feature]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-scalar-pointer-ops"})
        if selected("build-native-readonly-scalar-static"):
            path = source("build-native-readonly-scalar-static",
                          "static NUMBER: i32 = BASE + 2\n"
                          "static BASE: i32 = 40\n"
                          "fn value(read slot: i32): i32 { slot }\n"
                          "fn main(): i32 { if NUMBER == value(read NUMBER) && NUMBER == value(NUMBER) { NUMBER } else { 0 } }\n")
            output = directory / "native-readonly-scalar-static"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            ir = output.with_suffix(".ll")
            run([native, "build", str(path), "--profile", "debug", "--emit", "llvm", "-o", str(ir)], env=llvm_env)
            text = ir.read_text()
            symbol = re.search(r"(@[\w.]+) = private constant i32 42\b", text)
            assert symbol is not None, text
            assert re.search(rf"load i32, ptr {re.escape(symbol[1])}\b", text), text
            for phase, declaration in (
                ("constant", "static FIRST: i32 = SECOND\nstatic SECOND: i32 = FIRST\n"),
                ("constant", "fn value(): i32 { 42 }\nstatic NUMBER: i32 = value()\n"),
                ("ownership", "static NUMBER: i32 = 42\n"
                 "fn change(mut slot: i32): Unit { slot = 0 }\n"
                 "fn bad(): Unit { change(mut NUMBER) }\n"),
            ):
                path.write_text(declaration + "fn main(): i32 { 0 }\n")
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert f"error[{phase}]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-readonly-scalar-static"})
        if selected("build-native-atomic-pointer-load"):
            setup = (
                "static SLOT: core.sync.atomic.AtomicPtr<u8> = "
                "core.sync.atomic.AtomicPtr<u8>.new(core.ptr.null_mut<u8>())\n"
                "fn empty(read slot: core.sync.atomic.AtomicPtr<u8>, order: core.sync.atomic.Ordering): bool {\n"
                "    slot.load(order) == core.ptr.null_mut<u8>()\n"
                "}\n"
            )
            path = directory / "atomic-pointer-load.mt"
            output = directory / "native-atomic-pointer-load"
            library = directory / "atomic-pointer-library"
            core = library / "core"
            core.mkdir(parents=True, exist_ok=True)
            (core / "module.mt").write_text("")
            tools = ((executable, []), (native, ["--library-dir", str(library)]))
            for orders, status in ((("Relaxed", "Acquire", "SeqCst"), 42), (("Release",), -signal.SIGABRT)):
                condition = " && ".join(f"empty(read SLOT, core.sync.atomic.Ordering.{order})" for order in orders)
                path.write_text(setup + f"fn main(): i32 {{ if {condition} {{ 42 }} else {{ 1 }} }}\n")
                for tool, options in tools:
                    run([tool, "build", str(path), "--profile", "debug", "-o", str(output), *options], env=llvm_env)
                    run([str(output)], status)
            path.write_text(setup.replace("null_mut<u8>()", "null_mut<u32>()", 1) + "fn main(): i32 { 0 }\n")
            for tool, options in tools:
                rejected = run([tool, "check", str(path), *options], 1)
                assert "error[type]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-atomic-pointer-load"})
        if selected("build-native-atomic-pointer-cas"):
            setup = (
                "static SLOT: core.sync.atomic.AtomicPtr<u8> = "
                "core.sync.atomic.AtomicPtr<u8>.new(core.ptr.null_mut<u8>())\n"
                'extern "C" { unsafe fn malloc(size: usize): ptr<mut u8>; unsafe fn free(p: ptr<mut u8>): Unit; }\n'
                "fn exchange(read slot: core.sync.atomic.AtomicPtr<u8>, expected: ptr<mut u8>, desired: ptr<mut u8>,\n"
                "    order: core.sync.atomic.Ordering): Outcome<ptr<mut u8>, ptr<mut u8>> {\n"
                "    slot.compare_exchange(expected, desired, core.sync.atomic.Ordering.Relaxed, order)\n"
                "}\n"
            )
            path = source("build-native-atomic-pointer-cas", setup + (
                "fn main(): i32 {\n"
                "    let empty = core.ptr.null_mut<u8>()\n"
                "    let published = unsafe { malloc(1usize) }\n"
                "    if published == empty { return 1 }\n"
                "    match exchange(read SLOT, empty, published, core.sync.atomic.Ordering.Acquire) {\n"
                "        success(old) => { if old != empty { return 2 } }, failure(_) => { return 3 }\n"
                "    }\n"
                "    match exchange(read SLOT, empty, empty, core.sync.atomic.Ordering.SeqCst) {\n"
                "        success(_) => { return 4 }, failure(old) => { if old != published { return 5 } }\n"
                "    }\n"
                "    match exchange(read SLOT, published, empty, core.sync.atomic.Ordering.SeqCst) {\n"
                "        success(old) => { if old != published { return 6 } }, failure(_) => { return 7 }\n"
                "    }\n"
                "    unsafe { free(published) }\n"
                "    42\n"
                "}\n"
            ))
            output = directory / "native-atomic-pointer-cas"
            library = directory / "atomic-pointer-library"
            core = library / "core"
            core.mkdir(parents=True, exist_ok=True)
            (core / "module.mt").write_text("")
            tools = ((executable, []), (native, ["--library-dir", str(library)]))
            for tool, options in tools:
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output), *options], env=llvm_env)
                    run([str(output)], 42)
            invalid = (
                "fn main(): i32 {\n"
                "    let empty = core.ptr.null_mut<u8>()\n"
                "    match exchange(read SLOT, empty, empty, core.sync.atomic.Ordering.Release) {\n"
                "        success(_) => 1, failure(_) => 2\n"
                "    }\n"
                "}\n"
            )
            path.write_text(setup + invalid)
            for tool, options in tools:
                run([tool, "build", str(path), "--profile", "debug", "-o", str(output), *options], env=llvm_env)
                run([str(output)], -signal.SIGABRT)
            path.write_text(setup + invalid.replace("read SLOT, empty,", "read SLOT, core.ptr.null_mut<i32>(),"))
            for tool, options in tools:
                rejected = run([tool, "check", str(path), *options], 1)
                assert "error[type]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-atomic-pointer-cas"})
        if selected("build-native-integer-big-endian-bytes"):
            path = source("build-native-integer-big-endian-bytes",
                          "fn tail(read bytes: [u8]): u8 { bytes[bytes.len() - 1usize] }\n"
                          "fn size_bytes(count: u64): i32 {\n"
                          "    let bytes = count.to_be_bytes()\n"
                          "    if bytes[0] == 0x80u8 && bytes[1] == 0x17u8 && tail(bytes) == 42u8 { 42 } else { 1 }\n"
                          "}\n"
                          "fn main(): i32 {\n"
                          "    let signed = (-32767i16).to_be_bytes()\n"
                          "    let single = 9u8.to_be_bytes()\n"
                          "    let wide = 0xff000000000000000000000000000075u128.to_be_bytes()\n"
                          "    if signed[0] == 128u8 && signed[1] == 1u8 && single[0] == 9u8 &&\n"
                          "        wide[0] == 255u8 && wide[15] == 117u8 { size_bytes(0x801700000000002au64) } else { 2 }\n"
                          "}\n")
            output = directory / "native-integer-big-endian-bytes"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            path.write_text("fn main(): i32 { let _ = 42u64.to_be_bytes(1); 0 }\n")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[type]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-integer-big-endian-bytes"})
        if selected("build-native-throwing-copy-tuple"):
            path = source("build-native-throwing-copy-tuple", """\
copy type Layout { size: usize }
copy type AllocError { code: usize }
alias Pair = (Layout, usize)

fn extent<T>(fail: bool): (Layout, usize) throws AllocError {
    if fail { throw AllocError(7usize) } else { (Layout(16usize), 26usize) }
}
fn readback(fail: bool): i32 throws AllocError {
    let pair: Pair = try extent<u8>(fail)
    (pair.0.size + pair.1) as i32
}
fn observed(fail: bool): i32 {
    let result = capture readback(fail)
    match take result {
        success(value) => value,
        failure(error) => error.code as i32
    }
}
fn main(): i32 {
    if observed(false) == 42 && observed(true) == 7 { 0 } else { 1 }
}
""")
            output = directory / "native-throwing-copy-tuple"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 0)
            evidence["cases"].append({"name": "build-native-throwing-copy-tuple"})
        if selected("build-native-dependent-copy-tuple"):
            program = """\
module pairs {
    pub fn pair<T>(take value: T): (T, usize) { (take value, 26usize) }
}
alias Pair = (u16, usize)
fn main(): i32 {
    let first: Pair = pairs.pair<u16>(10u16)
    let second = pairs.pair<u32>(6u32)
    let reused = pairs.pair<u32>(0u32)
    (first.0 as usize + second.0 as usize + first.1 + reused.0 as usize) as i32
}
"""
            path = source("build-native-dependent-copy-tuple", program)
            output = directory / "native-dependent-copy-tuple"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            path.write_text(program.replace("(take value, 26usize)", "(take value, false)"))
            for tool in (executable, native):
                assert "error[type]" in run([tool, "check", str(path)], 1).stderr
            evidence["cases"].append({"name": "build-native-dependent-copy-tuple"})
        if selected("build-native-enum-read-receiver"):
            path = source("build-native-enum-read-receiver", """\
@layout(i8)
copy enum Ordering { Less = -1; Equal = 0; Greater = 1 }
extend Ordering {
    fn Less(): bool { match self { Ordering.Less => true, Ordering.Equal => false, Ordering.Greater => false } }
    fn is_lt(): bool { self.Less() }
    fn is_ge(): bool { !self.is_lt() }
    fn then(other: Ordering): Ordering {
        match self { Ordering.Equal => other, Ordering.Less => Ordering.Less, Ordering.Greater => Ordering.Greater }
    }
}
copy type Control { flag: bool }
extend Control { fn is_lt(): bool { self.flag } }
fn main(): i32 {
    let less = Ordering.Less
    let equal = Ordering.Equal
    let greater = Ordering.Greater
    let control = Control(false)
    if less.is_lt() && !control.is_lt() && equal.then(greater).is_ge() &&
        Ordering.Equal.then(less).is_lt() && (read greater).is_ge() { 42 } else { 1 }
}
""")
            output = directory / "native-enum-read-receiver"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            evidence["cases"].append({"name": "build-native-enum-read-receiver"})
        if selected("build-native-generic-scoped-capture"):
            path = source("build-native-generic-scoped-capture", """\
copy type Value { code: i32 }
copy type Failure { code: i32 }
fn choose(fail: bool): Value throws Failure {
    if fail { throw Failure(7) } else { Value(42) }
}
fn observe<T>(fail: bool): Value {
    let result = capture choose(fail)
    match take result {
        success(value) => { let fail = value; fail },
        failure(_) => Value(7)
    }
}
fn main(): i32 {
    if observe<u8>(false).code == 42 && observe<u8>(true).code == 7 { 0 } else { 1 }
}
""")
            output = directory / "native-generic-scoped-capture"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 0)
            evidence["cases"].append({"name": "build-native-generic-scoped-capture"})
        if selected("build-native-scalar-enum-witness"):
            contract = """\
@layout(i8)
copy enum Ordering { Less = -1; Equal = 0; Greater = 1 }
extend Ordering {
    fn is_lt(): bool { match self { Ordering.Less => true, Ordering.Equal => false, Ordering.Greater => false } }
}
interface Compare { fn compare(read other: Self): Ordering; }
"""
            implementation = """\
extend usize implements Compare {
    fn compare(read other: usize): Ordering {
        if self < other { Ordering.Less } else if self == other { Ordering.Equal } else { Ordering.Greater }
    }
}
fn main(): i32 {
    let left = 40usize
    let right = 42usize
    if left.compare(right).is_lt() && !right.compare(read left).is_lt() &&
        !(42usize).compare(42usize).is_lt() { 42 } else { 1 }
}
"""
            path = source("build-native-scalar-enum-witness", contract + implementation)
            mismatch = source("scalar-enum-witness-access-mismatch", contract +
                              implementation.replace("fn compare(read other: usize)", "fn compare(other: usize)"))
            output = directory / "native-scalar-enum-witness"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
                result = run([tool, "check", str(mismatch)], 1)
                assert "error[type]:" in result.stderr, result.stderr
            evidence["cases"].append({"name": "build-native-scalar-enum-witness"})
        if selected("build-native-direct-callback"):
            path = source("build-native-direct-callback", """\
extern "C" { unsafe fn putchar(code: i32): i32; }

type State<T> {
    count: i32
    marker: ptr<mut T>
    drop { let _ = unsafe { putchar(self.count) } }
}
alias Payload = State<u8>
unsafe const fn make<T>(count: i32, marker: ptr<mut T>): State<T> { State(count, marker) }

fn invoke<T, F: fn(): T>(take initialize: F): T { initialize() }
fn answer(): i32 { 42 }

fn main(): i32 {
    {
        let first = invoke(fn(): Payload { unsafe { make<u8>(65i32, core.ptr.null_mut<u8>()) } })
        if first.count != 65i32 { return 1 }
    }
    let second = invoke(fn(): Payload { unsafe { make<u8>(66i32, core.ptr.null_mut<u8>()) } })
    if second.count == 66i32 { invoke(answer) } else { 1 }
}
""")
            output = directory / "native-direct-callback"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    result = run([str(output)], 42)
                    assert result.stdout == "AB", result.stdout
            mismatch = source("direct-callback-result-mismatch", """\
fn invoke<T, F: fn(): T>(take initialize: F): T { initialize() }
fn answer(): bool { true }
fn main(): i32 { invoke(answer) }
""")
            for tool in (executable, native):
                result = run([tool, "check", str(mismatch)], 1)
                assert "error[type]:" in result.stderr, result.stderr
            evidence["cases"].append({"name": "build-native-direct-callback"})
        if selected("build-native-owned-optional-cell"):
            path = source("build-native-owned-optional-cell", """\
extern "C" { unsafe fn putchar(code: i32): i32; }

type State<T> {
    count: i32
    marker: ptr<mut T>
    drop { let _ = unsafe { putchar(self.count) } }
}
alias Payload = State<u8>
unsafe const fn make<T>(count: i32, marker: ptr<mut T>): State<T> { State(count, marker) }
static SLOT: core.cell.UnsafeCell<Payload?> = core.cell.UnsafeCell.new(none)

fn load(): i32 {
    match unsafe { read *SLOT.get() } {
        present(value) => value.count,
        none => 0
    }
}
fn main(): i32 {
    let before = load()
    unsafe { *SLOT.get() = present(make<u8>(65, core.ptr.null_mut<u8>())) }
    let first = load()
    unsafe { *SLOT.get() = present(make<u8>(66, core.ptr.null_mut<u8>())) }
    let second = load()
    unsafe { *SLOT.get() = none }
    let after = load()
    if before == 0 && first == 65 && second == 66 && after == 0 { 42 } else { 1 }
}
""")
            output = directory / "native-owned-optional-cell"
            library = directory / "optional-cell-library"
            core = library / "core"
            core.mkdir(parents=True, exist_ok=True)
            (core / "module.mt").write_text("")
            tools = ((executable, []), (native, ["--library-dir", str(library)]))
            for tool, options in tools:
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output), *options], env=llvm_env)
                    result = run([str(output)], 42)
                    assert result.stdout == "AB", result.stdout
            program = path.read_text()
            for old, new, phase in (
                ("unsafe { *SLOT.get() = none }", "*SLOT.get() = none", "unsafe"),
                ("present(value) => value.count,", "present(value) => { value.count = 0; 0 },", "ownership"),
                ("present(value) => value.count,", "present(value) => { let moved = take value; moved.count },", "ownership"),
                ("present(make<u8>(65, core.ptr.null_mut<u8>()))", "present(65)", "type"),
                ("match unsafe { read *SLOT.get() }", "match unsafe { read *SLOT.get(); }", "type"),
            ):
                path.write_text(program.replace(old, new))
                for tool, options in tools:
                    rejected = run([tool, "check", str(path), *options], 1)
                    assert f"error[{phase}]:" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-owned-optional-cell"})
        if selected("build-native-sourced-cell-result"):
            path = source("build-native-sourced-cell-result", """\
type State { count: i32 }
static SLOT: core.cell.UnsafeCell<State?> = core.cell.UnsafeCell.new(none)

fn state(read cell: core.cell.UnsafeCell<State?>, read other: core.cell.UnsafeCell<State?>): read State from cell {
    match unsafe { read *cell.get() } {
        present(payload) => read payload,
        none => core.intrinsics.abort()
    }
}
fn main(): i32 {
    unsafe { *SLOT.get() = present(State(42i32)) }
    state(SLOT, SLOT).count
}
""")
            library = directory / "sourced-cell-library"
            core = library / "core"
            core.mkdir(parents=True, exist_ok=True)
            (core / "module.mt").write_text("")
            output = directory / "native-sourced-cell-result"
            options = ["--library-dir", str(library)]
            run([native, "build", str(path), "-o", str(output), *options], env=llvm_env)
            run([str(output)], 42)
            path.write_text(path.read_text().replace("read *cell.get()", "read *other.get()"))
            rejected = run([native, "check", str(path), *options], 1)
            assert "error[region]:" in rejected.stderr and "declared input source" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-sourced-cell-result"})
        if selected("build-native-generic-sourced-ref-cell"):
            path = source("build-native-generic-sourced-ref-cell", """\
extern "C" { unsafe fn putchar(value: i32): i32; }
static FIRST: core.cell.UnsafeCell<core.cell.RefCell<i32>?> = core.cell.UnsafeCell.new(none)
static SECOND: core.cell.UnsafeCell<core.cell.RefCell<i32>?> = core.cell.UnsafeCell.new(none)

fn state<T, F: fn(): T>(read cell: core.cell.UnsafeCell<core.cell.RefCell<T>?>,
    read other: core.cell.UnsafeCell<core.cell.RefCell<T>?>, take initialize: F): read core.cell.RefCell<T> from cell {
    match unsafe { read *cell.get() } {
        present(payload) => { return read payload },
        none => {}
    }
    let initialized = core.cell.RefCell.new(initialize())
    unsafe { *cell.get() = present(initialized) }
    match unsafe { read *cell.get() } {
        present(payload) => read payload,
        none => core.intrinsics.abort()
    }
}
fn initialize(): i32 {
    let _ = unsafe { putchar(65) }
    42
}
fn observe(read _value: core.cell.RefCell<i32>): Unit {}
fn main(): i32 {
    observe(state(FIRST, SECOND, initialize))
    observe(state(FIRST, SECOND, initialize))
    observe(state(SECOND, FIRST, initialize))
    42
}
""")
            library = directory / "generic-sourced-ref-cell-library"
            core = library / "core"
            core.mkdir(parents=True, exist_ok=True)
            (core / "module.mt").write_text("")
            output = directory / "native-generic-sourced-ref-cell"
            for tool, options in ((executable, []), (native, ["--library-dir", str(library)])):
                run([tool, "build", str(path), "-o", str(output), *options], env=llvm_env)
                result = run([str(output)], 42)
                assert result.stdout == "AA", result.stdout
            path.write_text(path.read_text().replace("read *cell.get()", "read *other.get()", 1))
            rejected = run([native, "check", str(path), "--library-dir", str(library)], 1)
            assert "error[region]:" in rejected.stderr and "declared input source" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-generic-sourced-ref-cell"})
        if selected("build-native-ref-cell-storage"):
            path = source("build-native-ref-cell-storage", """\
extern "C" { unsafe fn putchar(value: i32): i32; }
type Payload<T> {
    value: i32
    marker: ptr<mut T>
    drop { let _ = unsafe { putchar(self.value) } }
}
alias Stored = core.cell.RefCell<Payload<u8>>
fn payload<T>(value: i32, marker: ptr<mut T>): Payload<T> { Payload(value, marker) }
fn consume(take cell: Stored): Unit { let _ = take cell }
fn main(): i32 {
    consume(core.cell.RefCell.new(payload<u8>(65, core.ptr.null_mut<u8>())))
    let _ = core.cell.RefCell.new(1u16)
    if core.mem.size_of<core.cell.RefCell<u8>>() == 16usize &&
       core.mem.align_of<Stored>() == 8usize { 42 } else { 1 }
}
""")
            library = directory / "ref-cell-library"
            core = library / "core"
            core.mkdir(parents=True, exist_ok=True)
            (core / "module.mt").write_text("")
            output = directory / "native-ref-cell-storage"
            for tool, options in ((executable, []), (native, ["--library-dir", str(library)])):
                run([tool, "build", str(path), "-o", str(output), *options], env=llvm_env)
                result = run([str(output)], 42)
                assert result.stdout == "A", result.stdout
            path.write_text(path.read_text() + "copy type InvalidCopy { cell: core.cell.RefCell<u8> }\n")
            for tool, options in ((executable, []), (native, ["--library-dir", str(library)])):
                rejected = run([tool, "check", str(path), *options], 1)
                assert "error[type]:" in rejected.stderr and "Copy" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-ref-cell-storage"})
        if selected("build-native-owned-tuple-outcome"):
            path = source("build-native-owned-tuple-outcome", """\
extern "C" { unsafe fn putchar(value: i32): i32; }
type Handle {
    tag: i32
    drop { let _ = unsafe { putchar(self.tag) } }
}
fn fail_or_ok(fail: bool): Unit throws i32 {
    if fail { throw 7 }
}
fn make_parts(tag: i32, fail: bool): (Handle, Outcome<Unit, i32>) {
    (Handle(tag), capture fail_or_ok(fail))
}
fn main(): i32 {
    let (h1, out1) = make_parts(65, false)
    let ok1 = match out1 {
        success(_) => 10,
        failure(_) => 0
    }
    let parts = make_parts(66, true)
    let _ = parts.1
    let h2 = parts.0
    let h3 = make_parts(67, false).0
    let sum = ok1 + h1.tag + h2.tag + h3.tag
    if sum == 208 { 42 } else { 1 }
}
""")
            output = directory / "native-owned-tuple-outcome"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    result = run([str(output)], 42)
                    assert result.stdout == "CBA", result.stdout
            program = path.read_text()
            path.write_text(program.replace("let h2 = parts.0", "let h2 = parts.0\n    let h2_dup = parts.0"))
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[ownership]:" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-owned-tuple-outcome"})
        if selected("build-native-throwing-inherent-method"):
            path = source("build-native-throwing-inherent-method", """\
extern "C" { unsafe fn putchar(value: i32): i32; }
type Guard {
    tag: i32
    drop { let _ = unsafe { putchar(self.tag) } }
}
extend Guard {
    static fn make(tag: i32, fail: bool): Guard throws i32 {
        let g = Guard(tag)
        if fail { throw 9 }
        g
    }
    fn step(delta: i32): i32 throws i32 {
        if delta < 0 { throw -delta }
        self.tag + delta
    }
}
fn run_ok(): i32 throws i32 {
    let g = try Guard.make(65, false)
    try g.step(2)
}
fn main(): i32 {
    let a = match capture run_ok() {
        success(v) => v,
        failure(_) => 0
    }
    let b = match take capture Guard.make(66, true) {
        success(_) => 0,
        failure(e) => e
    }
    if a == 67 && b == 9 { 42 } else { 1 }
}
""")
            output = directory / "native-throwing-inherent-method"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    result = run([str(output)], 42)
                    assert result.stdout == "AB", result.stdout
            program = path.read_text()
            path.write_text(program.replace("try g.step(2)", "g.step(2)"))
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[effects]:" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-throwing-inherent-method"})
        if selected("build-native-take-method"):
            path = source("build-native-take-method", """\
extern "C" { unsafe fn putchar(value: i32): i32; }
type Token {
    tag: i32
    drop { let _ = unsafe { putchar(self.tag) } }
}
extend Token {
    take fn into_tag(): i32 { self.tag }
    static fn read_tag(read token: Token): i32 { token.tag }
    static fn consume_tag(take token: Token): i32 { token.into_tag() }
}
fn borrowed(read t: Token): i32 { Token.read_tag(t) }
fn main(): i32 {
    let a = Token(65)
    let seen = borrowed(a)
    let x = a.into_tag()
    let y = Token(66).into_tag()
    let z = Token.consume_tag(Token(67))
    if seen == 65 && x == 65 && y == 66 && z == 67 { 42 } else { 1 }
}
""")
            output = directory / "native-take-method"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    result = run([str(output)], 42)
                    assert result.stdout == "ABC", result.stdout
            program = path.read_text()
            for old, new in (
                ("Token.read_tag(t)", "t.into_tag()"),
                ("let x = a.into_tag()", "let x = a.into_tag()\n    let _again = a.into_tag()"),
            ):
                path.write_text(program.replace(old, new))
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert "error[ownership]:" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-take-method"})
        if selected("build-native-floats"):
            path = source("build-native-floats", """\
const HALF: f64 = 0.5
const SCALE: f32 = 2.5f32
static BIAS: f64 = -1.25

fn mix(a: f64, b: f32): i32 {
    let sum = a + (b as f64) * (SCALE as f64) + HALF + BIAS
    let neg = -sum
    let prod = (-neg) * 2.0
    let rem = prod % 5.0
    let ok_cmp = prod > 10.0 && rem >= 0.0 && !(a != a)
    let nan = (0.0 / 0.0)
    let nan_neq = nan != nan
    let nan_sat = nan as i32
    let hi_sat = 1.0e30 as i32
    if ok_cmp && nan_neq && nan_sat == 0 && hi_sat == 2147483647 {
        (prod as i32) + 27
    } else { 1 }
}
fn main(): i32 {
    mix(2.0, 2.5f32)
}
""")
            output = directory / "native-floats"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            evidence["cases"].append({"name": "build-native-floats"})
        if selected("build-native-let-else-and-unit-fn"):
            path = source("build-native-let-else-and-unit-fn", """\
extern "C" { unsafe fn putchar(value: i32): i32; }
type Guard {
    tag: i32
    drop { let _ = unsafe { putchar(self.tag) } }
}
copy enum Shape { Empty, Pair(i32, i32) }
unsafe fn emit_char(code: i32) {
    let _ = putchar(code)
}
fn make_guard(tag: i32, fail: bool): Guard throws i32 {
    if fail { throw 9 }
    Guard(tag)
}
fn run_outcome(fail: bool): i32 {
    let success(g) = capture make_guard(65, fail) else {
        unsafe { emit_char(66) }
        return 10
    }
    g.tag
}
fn run_optional(value: i32?): i32 {
    let present(n) = value else { return 5 }
    n + 1
}
fn run_enum(shape: Shape): i32 {
    let Shape.Pair(a, b) = shape else { return 3 }
    a + b
}
fn run_loop(): i32 {
    var i = 0
    var sum = 0
    while i < 4 {
        let item: i32? = if i < 3 { present(i + 1) } else { none }
        let present(v) = item else { break }
        sum = sum + v
        i = i + 1
    }
    sum
}
fn main(): i32 {
    let a = run_outcome(false)
    let b = run_outcome(true)
    let c = run_optional(present(4)) + run_optional(none)
    let d = run_enum(Shape.Pair(2, 3)) + run_enum(Shape.Empty)
    let e = run_loop()
    if a == 65 && b == 10 && c == 10 && d == 8 && e == 6 { 42 } else { 1 }
}
""")
            output = directory / "native-let-else"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    result = run([str(output)], 42)
                    assert result.stdout == "AB", result.stdout
            program = path.read_text()
            path.write_text(program.replace("else { return 5 }", "else { 5 }"))
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[type]:" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-let-else-and-unit-fn"})
        if selected("build-native-generic-enum"):
            path = source("build-native-generic-enum", """\
copy enum Poll<T> { Ready(T); Pending }
copy enum Flow<B, C = Unit> { Continue(C); Break(B) }

fn make_poll(ready: bool): Poll<i32> {
    if ready { Poll.Ready(30) } else { Poll.Pending }
}
fn make_flow(stop: bool): Flow<i32> {
    if stop { Flow.Break(12) } else { Flow.Continue(()) }
}
fn make_flow_pair(stop: bool): Flow<i32, i32> {
    if stop { Flow.Break(5) } else { Flow.Continue(7) }
}
fn main(): i32 {
    let a = match make_poll(true) {
        Poll.Ready(v) => v,
        Poll.Pending => 0
    }
    let b = match make_poll(false) {
        Poll.Ready(v) => v,
        Poll.Pending => 1
    }
    let Flow.Break(c) = make_flow(true) else { return 2 }
    let d = match make_flow_pair(false) {
        Flow.Continue(v) => v,
        Flow.Break(v) => v
    }
    if a == 30 && b == 1 && c == 12 && d == 7 { 42 } else { 1 }
}
""")
            output = directory / "native-generic-enum"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            evidence["cases"].append({"name": "build-native-generic-enum"})
        if selected("build-native-owned-enum"):
            path = source("build-native-owned-enum", """\
extern "C" { unsafe fn putchar(value: i32): i32; }
type Guard {
    tag: i32
    drop { let _ = unsafe { putchar(self.tag) } }
}
enum Resource { Open(Guard, i32); Closed }
copy enum Poll<T> { Ready(T); Pending }

fn make_resource(tag: i32, open: bool): Resource {
    if open { Resource.Open(Guard(tag), 10) } else { Resource.Closed }
}
fn make_poll(tag: i32, ready: bool): Poll<Guard> {
    if ready { Poll.Ready(Guard(tag)) } else { Poll.Pending }
}
fn run_let_else(ready: bool): i32 {
    let Poll.Ready(g) = make_poll(68, ready) else { return 5 }
    g.tag
}
fn main(): i32 {
    let _ = make_resource(65, true)
    let r1 = make_resource(66, true)
    let a = match take r1 {
        Resource.Open(g, n) => g.tag + n,
        Resource.Closed => 0
    }
    let r2 = make_resource(67, true)
    let b = match take r2 {
        Resource.Closed => 0,
        _ => 7
    }
    let c = run_let_else(true)
    let d = run_let_else(false)
    if a == 76 && b == 7 && c == 68 && d == 5 { 42 } else { 1 }
}
""")
            output = directory / "native-owned-enum"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    result = run([str(output)], 42)
                    assert result.stdout == "ABCD", result.stdout
            program = path.read_text()
            path.write_text(program.replace("let r2 = make_resource(67, true)",
                "let _again = match take r1 { Resource.Open(g, n) => g.tag + n, Resource.Closed => 0 }\n    let r2 = make_resource(67, true)"))
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[ownership]:" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-owned-enum"})
        if selected("build-native-unsafe-interface-default"):
            path = source("build-native-unsafe-interface-default", """\
unsafe interface RawStore {
    unsafe fn load(offset: i32): i32;
    unsafe fn load_twice(offset: i32): i32 {
        unsafe { self.load(offset) + self.load(offset) }
    }
}
copy type Store { base: i32 }
unsafe extend Store implements RawStore {
    unsafe fn load(offset: i32): i32 { self.base + offset }
}
fn main(): i32 {
    let s = Store(20)
    unsafe { s.load_twice(1) }
}
""")
            output = directory / "native-unsafe-interface-default"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    run([str(output)], 42)
            path.write_text(path.read_text().replace("unsafe { s.load_twice(1) }", "s.load_twice(1)"))
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[unsafe]:" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-unsafe-interface-default"})
        if selected("build-native-try-outcome"):
            path = source("build-native-try-outcome", """\
extern "C" { unsafe fn putchar(value: i32): i32; }
type Guard {
    tag: i32
    drop { let _ = unsafe { putchar(self.tag) } }
}
fn produce(tag: i32, fail: bool): Guard throws i32 {
    if fail { throw 7 }
    Guard(tag)
}
fn forward(tag: i32, fail: bool): Guard throws i32 {
    let outcome = capture produce(tag, fail)
    try outcome
}
fn main(): i32 {
    let a = match take capture forward(65, false) {
        success(g) => g.tag,
        failure(_) => 0
    }
    let b = match take capture forward(66, true) {
        success(_) => 0,
        failure(e) => e
    }
    if a == 65 && b == 7 { 42 } else { 1 }
}
""")
            output = directory / "native-try-outcome"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                    result = run([str(output)], 42)
                    assert result.stdout == "A", result.stdout
            evidence["cases"].append({"name": "build-native-try-outcome"})
        if selected("build-native-async-await"):
            path = source("build-native-async-await", """\
extern "C" { unsafe fn putchar(value: i32): i32; }
copy enum Poll<T> { Ready(T); Pending }
type Count { left: i32 }
extend Count {
    mut fn poll(): Poll<i32> {
        if self.left == 0 { Poll.Ready(10) } else {
            self.left = self.left - 1
            Poll.Pending
        }
    }
}
async fn add(a: i32, b: i32): i32 {
    let base = 5
    var acc = a
    let x = await Count(2)
    acc = acc + x + base
    let y = await Count(1)
    acc + y + b
}
async fn nested(): i32 {
    let v = await add(1, 2)
    v + 14
}
async fn lazy_log(ch: i32): i32 {
    let _ = unsafe { putchar(ch) }
    7
}
async fn checked_async(fail: bool): i32 throws i32 {
    let x = await Count(1)
    if fail { throw 9 }
    x + 3
}
fn main(): i32 {
    var f = nested()
    var pending = 0
    var result = 0
    while true {
        match f.poll() {
            Poll.Ready(v) => { result = v; break },
            Poll.Pending => { pending = pending + 1 }
        }
    }
    var lazy = lazy_log(66)
    let _ = unsafe { putchar(65) }
    let b = match lazy.poll() {
        Poll.Ready(v) => v,
        Poll.Pending => 0
    }
    var ok_f = checked_async(false)
    var ok_val = 0
    while true {
        match ok_f.poll() {
            Poll.Ready(out) => {
                ok_val = match out { success(v) => v, failure(_) => 0 }
                break
            },
            Poll.Pending => {}
        }
    }
    var err_f = checked_async(true)
    var err_val = 0
    while true {
        match err_f.poll() {
            Poll.Ready(out) => {
                err_val = match out { success(_) => 0, failure(e) => e }
                break
            },
            Poll.Pending => {}
        }
    }
    if result == 42 && pending == 3 && b == 7 && ok_val == 13 && err_val == 9 { 42 } else { 1 }
}
""")
            output = directory / "native-async-await"
            for profile in ("debug", "release"):
                run([native, "build", str(path), "--profile", profile, "-o", str(output)], env=llvm_env)
                result = run([str(output)], 42)
                assert result.stdout == "AB", result.stdout
            evidence["cases"].append({"name": "build-native-async-await"})
        if selected("build-native-abort"):
            helper = ("fn abort(): Never { core.intrinsics.abort() }\n"
                      "fn forward(_code: i32): Never { abort() }\n"
                      "fn choose(fatal: bool): i32 { if fatal { forward(0) } else { 42 } }\n")
            path = directory / "build-native-abort.mt"
            output = directory / "native-abort"
            for fatal, status in (("false", 42), ("true", -signal.SIGILL)):
                path.write_text(helper + f"fn main(): i32 {{ choose({fatal}) }}\n")
                for tool in (executable, native):
                    run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                    run([str(output)], status)
            path.write_text("fn main(): i32 { core.intrinsics.abort(1) }\n")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[type]" in rejected.stderr, rejected.stderr
            path.write_text("fn bad(): Never { () }\nfn main(): i32 { 0 }\n")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[type]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-abort"})
        if selected("build-native-c-exports"):
            package = directory / "c-export-library"
            package.mkdir(exist_ok=True)
            (package / "package.mettle").write_text(
                'name: "c-export-library"\nversion: "0.1.0"\nkind: "library"\nentry: "lib.mt"\n'
            )
            entry = package / "lib.mt"
            program = """\
extern "C" fn signed_byte(value: i8): i8 { value }
extern "C" fn unsigned_byte(value: u8): u8 { value }
extern "C" fn bridge(value: i8): i8 { signed_byte(value) }
"""
            entry.write_text(program)
            caller = directory / "c-export-caller.cpp"
            caller.write_text("""\
extern "C" signed char bridge(signed char);
extern "C" unsigned char unsigned_byte(unsigned char);
int main() { return bridge(-42) == -42 && unsigned_byte(250) == 250 ? 42 : 1; }
""")
            output = directory / "c-exports"
            object_file = directory / "c-exports.o"
            run([native, "build", str(package), "--emit", "object", "-o", str(object_file)], env=llvm_env)
            run([str(llvm / "clang++"), f"--ld-path={llvm / 'ld.lld'}",
                 str(caller), str(object_file), runtime, "-pthread", "-o", str(output)], env=llvm_env)
            run([str(output)], 42)
            (package / "other.mt").write_text("extern \"C\" fn signed_byte(value: i8): i8 { value }\n")
            entry.write_text("module other\n" + program)
            rejected = run([native, "check", str(package)], 1)
            assert "duplicate external C definition" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-c-exports"})
        if selected("build-native-object"):
            path = source("build-native-object", "fn twice(n: i32): i32 { n + n }\nfn main(): i32 { twice(21) }\n")
            output = directory / "native module.o"
            program = directory / "linked-object"
            command = [native, "build", str(path), "--emit", "object", "-o", str(output)]
            without_runtime = {**llvm_env, "METTLE_RUNTIME": str(directory / "missing.a")}
            run(command, env=without_runtime)
            run([str(llvm / "clang++"), f"--ld-path={llvm / 'ld.lld'}",
                 str(output), runtime, "-pthread", "-o", str(program)], env=llvm_env)
            run([str(program)], 42)
            built = output.read_bytes()
            rejected = run([*command, "--cc", str(directory / "missing-clang")], 1, env=without_runtime)
            assert "error[backend]" in rejected.stderr and output.read_bytes() == built, rejected.stderr
            assert not list(directory.glob(".mettle-llvm-*.tmp"))
            evidence["cases"].append({"name": "build-native-object"})
        if selected("build-native-executable"):
            path = source("build-native-executable", "fn twice(n: i32): i32 { n + n }\nfn main(): i32 { twice(21) }\n")
            output = directory / "native program"
            command = [native, "build", str(path), "-o", str(output)]
            run(command, env=llvm_env)
            run([str(output)], 42)
            built = output.read_bytes()
            result = run(command, 1, env={**llvm_env, "METTLE_RUNTIME": str(directory / "missing.a")})
            assert "error[link]" in result.stderr and output.read_bytes() == built, result.stderr
            assert not list(directory.glob(".mettle-llvm-*.tmp"))
            path.write_text("fn add(n: i32): i32 { n + 1 }\nfn main(): i32 { add(2147483647) }\n")
            run(command, env=llvm_env)
            run([str(output)], "trap")
            import shutil

            fixture = directory / "native-path-dependency"
            shutil.copytree(ROOT / "packages" / "path-dependency", fixture, dirs_exist_ok=True)
            run([native, "build", str(fixture / "app"), "-o", str(output)], env=llvm_env)
            run([str(output)])
            evidence["cases"].append({"name": "build-native-executable"})
        if selected("check-native-restricted-declarations"):
            root = directory / "restricted-declarations"
            outer = root / "outer"
            outer.mkdir(parents=True, exist_ok=True)
            entry = root / "main.mt"
            (outer / "module.mt").write_text("""\
pub module data
import self.data.{Alias, COUNT}
pub fn value(): i32 {
    let number: Alias = COUNT
    let pair = data.Pair(number)
    match data.Mode.Yes { data.Mode.Yes => pair.number }
}
""")
            (outer / "data.mt").write_text("""\
pub parent copy type Pair { pub number: i32 }
pub parent alias Alias = i32
pub parent copy enum Mode { Yes }
pub parent const COUNT: i32 = 40
internal const INTERNAL: i32 = 2
""")
            for tool in (executable, native):
                entry.write_text("module outer\nfn main(): i32 { outer.value() + outer.data.INTERNAL }\n")
                run([tool, "check", str(entry)])
                for expression in ("outer.data.COUNT", "outer.data.Pair(42).number"):
                    entry.write_text(f"module outer\nfn main(): i32 {{ {expression} }}\n")
                    result = run([tool, "check", str(entry)], 1)
                    assert "error[name]" in result.stderr, result
                entry.write_text("pub parent alias Alias = i32\nfn main(): i32 { 0 }\n")
                result = run([tool, "check", str(entry)], 1)
                assert "error[name]" in result.stderr and "'pub parent' needs a parent module" in result.stderr, result
            evidence["cases"].append({"name": "check-native-restricted-declarations"})
        if selected("run-native-program"):
            path = source("run-native-program", """\
extern "C" {
    fn mettle_rt_argc(): i32
    unsafe fn mettle_rt_argv(index: i32): ptr<read u8>
    unsafe fn puts(text: ptr<read u8>): i32
    fn getchar(): i32
}
fn main(): i32 {
    if mettle_rt_argc() != 4 { return 1 }
    let _ = unsafe { puts(mettle_rt_argv(1)) }
    let _ = unsafe { puts(mettle_rt_argv(2)) }
    let _ = unsafe { puts(mettle_rt_argv(3)) }
    getchar()
}
""")
            temporary = directory / "native run temporary"
            temporary.mkdir(exist_ok=True)
            run_env = {**llvm_env, "TMPDIR": str(temporary)}
            for tool in (executable, native):
                result = run([tool, "run", str(path), "--", "two words", "--flag", ""],
                             42, env=run_env, input_text="*")
                assert result.stdout == "two words\n--flag\n\n" and not result.stderr, result
                assert not list(temporary.iterdir())
                result = run([tool, "run", str(path), "--emit", "object"], 2, env=run_env)
                assert result.stderr == "mettle: invalid arguments; use --help\n", result
            path.write_text('extern "C" { fn abort(): Never }\nfn main(): i32 { abort() }\n')
            reference = run([executable, "run", str(path)], 128 + signal.SIGABRT, env=run_env)
            result = run([native, "run", str(path)], 128 + signal.SIGABRT, env=run_env)
            assert "program terminated by signal" in result.stderr and result.stderr == reference.stderr, result
            assert not list(temporary.iterdir())
            evidence["cases"].append({"name": "run-native-program"})
        if selected("fmt-native-files"):
            messy = "fn  main():i32{\n0\n}\n"
            expected = "fn main(): i32 {\n    0\n}\n"
            broken = "fn main(): i32 {\n"
            path = source("fmt-native-files", messy)
            invalid = source("fmt-native-invalid", broken)
            for tool in (executable, native):
                path.write_text(messy)
                path.chmod(0o751)
                mode = path.stat().st_mode & 0o777
                result = run([tool, "fmt", str(path), "--check"], 1)
                assert result.stdout == (f"{path}: would be reformatted (first difference at line 1)\n"
                                         "- fn  main():i32{\n+ fn main(): i32 {\n"), result
                assert path.read_text() == messy
                result = run([tool, "fmt", str(invalid), str(path)], 1)
                assert "error[parse]" in result.stderr and path.read_text() == expected, result
                assert invalid.read_text() == broken and (path.stat().st_mode & 0o777) == mode
                assert not run([tool, "fmt", str(path), "--check"]).stdout
            evidence["cases"].append({"name": "fmt-native-files"})
        if selected("doc-native-directory"):
            root = directory / "doc-native-root"
            for name in ("net", "target"):
                (root / name).mkdir(parents=True, exist_ok=True)
            (root / "net" / "module.mt").write_text(
                "//! HTTP module\n/// Sends a request.\npub fn send(): i32 { 42 }\n"
                "fn hidden(): i32 { 0 }\n")
            (root / "net" / "status.mt").write_text("/// See [missing].\npub fn ready(): bool { true }\n")
            (root / "target" / "module.mt").write_text("pub fn skipped(): i32 { 0 }\n")
            for suffix, tool in (("oracle", executable), ("native", native)):
                output = directory / f"native-doc-{suffix}"
                command = [tool, "doc", str(root), "-o", str(output)]
                result = run(command)
                assert result.stdout == f"mettle: documented 2 modules into {output}/index.html\n", result
                assert ("warning[doc-link]: cannot resolve documentation reference 'missing' "
                        "without a package name graph") in result.stderr, result
                page = (output / "net.html").read_text()
                assert "HTTP module" in page and "Sends a request." in page and "hidden" not in page
                assert 'id="ready"' in (output / "net.status.html").read_text()
                assert not (output / "target.html").exists()
                run([*command, "--private"])
                assert 'id="hidden"' in (output / "net.html").read_text()
                symlink = directory / f"native-doc-link-{suffix}"
                if not symlink.is_symlink():
                    symlink.symlink_to(output, target_is_directory=True)
                blocked = run([tool, "doc", str(root), "-o", str(symlink / "nested")], 1)
                assert "documentation output contains a symlink" in blocked.stderr, blocked
                assert not (output / "nested").exists()
            evidence["cases"].append({"name": "doc-native-directory"})
        if selected("clean-native-package-work"):
            for suffix, tool in (("oracle", executable), ("native", native)):
                root = directory / f"clean-{suffix}"
                target = root / "target"
                generated = target / "mettle"
                generated.mkdir(parents=True, exist_ok=True)
                (generated / "generated.mt").write_text("fn generated() {}")
                kept = target / "unrelated.txt"
                kept.write_text("keep")
                cache = directory / f"clean-cache-{suffix}"
                command = [tool, "clean", str(root), "--cache-dir", str(cache)]
                planned = run([*command, "--dry-run"])
                assert f"would remove {generated}\n" in planned.stdout and generated.exists(), planned
                removed = run(command)
                assert f"removed {generated}\n" in removed.stdout and not generated.exists(), removed
                assert kept.read_text() == "keep"
                foreign = directory / f"clean-foreign-{suffix}"
                (foreign / "mettle").mkdir(parents=True, exist_ok=True)
                alias = directory / f"clean-alias-{suffix}"
                alias.mkdir(exist_ok=True)
                if not (alias / "target").is_symlink():
                    (alias / "target").symlink_to(foreign, target_is_directory=True)
                refused = run([tool, "clean", str(alias), "--cache-dir", str(cache)], 1)
                assert "target is a symlink" in refused.stderr and (foreign / "mettle").is_dir(), refused
                cache.mkdir(exist_ok=True)
                marker = cache / "unrelated.txt"
                marker.write_text("keep")
                refused = run([tool, "clean", "--cache-dir", str(cache)], 1)
                assert "not a mettle store" in refused.stderr and marker.read_text() == "keep", refused
            evidence["cases"].append({"name": "clean-native-package-work"})
        if selected("lsp-native-stdio"):
            path = source("lsp-native-overlay", "fn disk_is_not_a_valid_program(\n")
            uri = path.as_uri()
            opened = {"uri": uri, "languageId": "mettle", "version": 1,
                      "text": "fn answer(): i32 { 42 }\n"}

            def frame(message):
                body = json.dumps({"jsonrpc": "2.0", **message}, ensure_ascii=False)
                return f"Content-Length: {len(body.encode())}\r\n\r\n{body}"

            packet = "".join(map(frame, [
                {"id": 1, "method": "initialize", "params": {}},
                {"method": "initialized", "params": {}},
                {"method": "textDocument/didOpen", "params": {"textDocument": opened}},
                {"method": "textDocument/didChange", "params": {
                    "textDocument": {"uri": uri, "version": 2},
                    "contentChanges": [{"text": "// 😀\nfn answer(\n"}]}},
                {"method": "textDocument/didClose", "params": {"textDocument": {"uri": uri}}},
            ])) + "Content-Length: 1\r\n\r\n{" + "".join(map(frame, [
                {"id": 2, "method": "shutdown", "params": None},
                {"method": "exit", "params": None},
            ]))
            for tool in (executable, native):
                response = run([tool, "lsp"], input_text=packet)
                remaining = response.stdout.encode()
                messages = []
                while remaining:
                    header, remaining = remaining.split(b"\n\n", 1)
                    size = int(header.removeprefix(b"Content-Length: "))
                    messages.append(json.loads(remaining[:size]))
                    remaining = remaining[size:]
                assert messages[0]["id"] == 1 and "capabilities" in messages[0]["result"]
                published = messages[1:4]
                assert all(message["method"] == "textDocument/publishDiagnostics"
                           and message["params"]["uri"] == uri for message in published), messages
                assert published[0]["params"]["diagnostics"] == published[2]["params"]["diagnostics"] == [], messages
                assert {issue["code"] for issue in published[1]["params"]["diagnostics"]} == {"parse"}, messages
                assert messages[4]["error"]["code"] == -32700 and messages[4]["id"] is None, messages
                assert messages[5] == {"jsonrpc": "2.0", "id": 2, "result": None}, messages
                run([tool, "lsp"], 1, input_text="Content-Length: 5\r\n\r\n{}")
            evidence["cases"].append({"name": "lsp-native-stdio"})
        if selected("build-native-control-flow"):
            path = source("build-native-control-flow",
                          "fn bad(n: i32): bool { 7 / n == 0 }\n"
                          "fn combine(a: i32, b: i32): i32 { a + b }\n"
                          "fn main(): i32 {\n"
                          "    combine(20, if false && bad(0) { 0 } else {\n"
                          "        if true || bad(0), false < true, () == () { 11 * 2 } else { 0 }\n"
                          "    })\n"
                          "}\n")
            output = directory / "control-flow"
            run([native, "build", str(path), "-o", str(output)], env=llvm_env)
            run([str(output)], 42)
            evidence["cases"].append({"name": "build-native-control-flow"})
        if selected("build-native-locals"):
            path = source("build-native-locals",
                          "fn add(a: i32, b: i32): i32 { a + b }\n"
                          "fn main(): i32 {\n"
                          "    var n: i32 = 1\n"
                          "    n += if true { n = 20; 2 } else { 40 }\n"
                          "    let result = add(n, if true {\n"
                          "        n = 19\n"
                          "        let n = 20\n"
                          "        let _ = n\n"
                          "        n\n"
                          "    } else { 0 })\n"
                          "    if n == 19 { n = 20 }\n"
                          "    if n == 20 { result } else { 0 }\n"
                          "}\n")
            output = directory / "locals"
            for compiler in (executable, native):
                run([compiler, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            evidence["cases"].append({"name": "build-native-locals"})
        if selected("build-native-while"):
            path = source("build-native-while",
                          "fn main(): i32 {\n"
                          "    var i = 0\n"
                          "    var sum = 0\n"
                          "    while i < 4, 40 / (4 - i) > 0 {\n"
                          "        let term = i + 1\n"
                          "        var inner = 0\n"
                          "        while inner < 2 { sum += term; inner += 1 }\n"
                          "        i += 1\n"
                          "    }\n"
                          "    sum + 22\n"
                          "}\n")
            output = directory / "while-loop"
            for compiler in (executable, native):
                run([compiler, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            evidence["cases"].append({"name": "build-native-while"})
        if selected("build-native-return"):
            path = source("build-native-return",
                          "fn add(a: i32, b: i32): i32 { a + b }\n"
                          "fn choose(flag: bool): i32 {\n"
                          "    add(20, if flag { return 7 } else { 22 })\n"
                          "}\n"
                          "fn both(flag: bool): i32 {\n"
                          "    if flag { return 14 } else { return 21 }\n"
                          "    return false\n"
                          "}\n"
                          "fn unit(): Unit { return }\n"
                          "fn from_loop(): i32 {\n"
                          "    while true { return 14 }\n"
                          "}\n"
                          "fn from_chain(flag: bool): i32 {\n"
                          "    if flag, true, { return 14 } { 0 } else { 7 }\n"
                          "}\n"
                          "fn main(): i32 {\n"
                          "    unit()\n"
                          "    while false { return true }\n"
                          "    let _ = false && { return true }\n"
                          "    if choose(false) != 42 || choose(true) != 7 { return 0 }\n"
                          "    if both(false) != 21 || from_chain(false) != 7 { return 1 }\n"
                          "    both(true) + from_loop() + from_chain(true)\n"
                          "}\n")
            output = directory / "early-return"
            for compiler in (executable, native):
                run([compiler, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            evidence["cases"].append({"name": "build-native-return"})
        if selected("build-native-loop-transfer"):
            path = source("build-native-loop-transfer",
                          "fn add(a: i32, b: i32): i32 { a + b }\n"
                          "fn main(): i32 {\n"
                          "    var i = 0\n"
                          "    let result = add(10, label outer: loop {\n"
                          "        i += 1\n"
                          "        let saved = i\n"
                          "        while true {\n"
                          "            let i = saved + 30\n"
                          "            if saved < 2 { continue label outer }\n"
                          "            break label outer i\n"
                          "        }\n"
                          "    })\n"
                          "    while { break } { i = 100 }\n"
                          "    result + i - 2\n"
                          "}\n")
            output = directory / "loop-transfer"
            for compiler in (executable, native):
                run([compiler, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            evidence["cases"].append({"name": "build-native-loop-transfer"})
        if selected("build-native-counted-range"):
            path = source("build-native-counted-range",
                          "fn add(a: i32, b: i32): i32 { a + b }\n"
                          "fn read_int(read value: i32): i32 { value }\n"
                          "fn main(): i32 {\n"
                          "    var sum = 0\n"
                          "    var bounds = 0\n"
                          "    let _ = add(10, {\n"
                          "        label count: for item in ({ bounds += 1; 1 })..({ bounds += 1; 4 }) {\n"
                          "            while true {\n"
                          "                if item == 2 { continue label count }\n"
                          "                sum += read_int(item)\n"
                          "                break\n"
                          "            }\n"
                          "        }\n"
                          "        0\n"
                          "    })\n"
                          "    for _ in 254u8..=255 { sum += 1; continue }\n"
                          "    for _ in 4..2 { return 1 }\n"
                          "    sum + bounds + 34\n"
                          "}\n")
            output = directory / "counted-range"
            for compiler in (executable, native):
                run([compiler, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            evidence["cases"].append({"name": "build-native-counted-range"})
        if selected("build-native-fixed-array-loop"):
            path = source("build-native-fixed-array-loop", """\
fn digit(read word: u32): u32 { word }
fn score(read words: [u32; 5]): u32 {
    var total = 0u32
    for word in read words {
        if word == 2u32 { continue }
        if word == 9u32 { break }
        let value = digit(word)
        if value != (take word) { return 0u32 }
        total = total * 10u32 + value
    }
    total
}
fn main(): i32 {
    var words = [1u32, 2u32, 3u32, 9u32, 8u32]
    let order = score(words)
    let empty: [u32; 0] = [0u32; 0]
    for _ in empty { return 1 }
    for word in words { if word == 9u32 { break } }
    words[0] = 29u32
    (order + words[0]) as i32
}
""")
            output = directory / "fixed-array-loop"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            path.write_text("""\
fn main(): i32 {
    var words = [1u32, 2u32]
    for word in words {
        words[0] = word
    }
    42
}
""")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert f"{path}:4:9: error[ownership]: access or storage conflicts with a live read loan" in rejected.stderr, rejected.stderr
            path.write_text("fn bad(read value: i32): i32 { take value }\nfn main(): i32 { 0 }\n")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert f"{path}:1:37: error[ownership]: cannot move out of a viewed place" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-fixed-array-loop"})
        if selected("build-native-unsigned"):
            path = source("build-native-unsigned",
                          "fn adjust(n: u8, flag: bool): u8 {\n"
                          "    var value: u8 = if flag { n } else { 0xff }\n"
                          "    value -= 1u8\n"
                          "    value *= 2\n"
                          "    return value + 2\n"
                          "}\n"
                          "fn main(): i32 {\n"
                          "    let quotient = 0xffff_ffffu32 / 2\n"
                          "    let inferred = 2147483646 + 1\n"
                          "    let remainder = 0xffff_ffffu32 % 256\n"
                          "    let wide: usize = 18446744073709551615\n"
                          "    let high = 2147483648u32\n"
                          "    if 2147483648 <= high, quotient == inferred, remainder == 255,\n"
                          "        wide / 2 == 9223372036854775807usize, wide % 256 == 255,\n"
                          "        high as i32 as usize == 18446744071562067968usize,\n"
                          "        high as usize == 2147483648, wide as u8 as u32 == 255 {\n"
                          "        adjust(21, true) as i32\n"
                          "    } else { 0 }\n"
                          "}\n")
            output = directory / "unsigned"
            for compiler in (executable, native):
                for profile in ("debug", "release"):
                    run([compiler, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            evidence["cases"].append({"name": "build-native-unsigned", "source_sha256": digest(path)})
        if selected("build-native-unsigned-checks"):
            output = directory / "unsigned-checks"
            for case, scalar, operator, lhs, rhs, wrapping in (
                ("add", "u8", "+", 255, 1, 0),
                ("sub", "u32", "-", 1, 4294967295, 2),
                ("mul", "usize", "*", 18446744073709551615, 2, 254),
                ("div-zero", "u32", "/", 17, 0, "trap"),
                ("rem-zero", "usize", "%", 17, 0, "trap"),
            ):
                path = source("unsigned-" + case,
                              f"fn op(a: {scalar}, b: {scalar}): {scalar} {{ a {operator} b }}\n"
                              f"fn main(): i32 {{ op({lhs}, {rhs}) as i32 }}\n")
                for profile, checks, expected in (("release", "on", "trap"), ("debug", "off", wrapping)):
                    run([native, "build", str(path), "-o", str(output), "--profile", profile,
                         "--overflow-checks", checks], env=llvm_env)
                    run([str(output)], expected)
            evidence["cases"].append({"name": "build-native-unsigned-checks"})
        if selected("build-native-unsigned-bits"):
            path = source("build-native-unsigned-bits",
                          "fn word(hi: u8, lo: u8): u32 { (hi as u32 << 24) | lo as u32 }\n"
                          "fn wide(flag: bool, n: u8): u64 {\n"
                          "    let result = if flag { 1u64 << n } else { 0u64 }\n"
                          "    result ^ 42\n"
                          "}\n"
                          "fn main(): i32 {\n"
                          "    let bits = word(128, 42)\n"
                          "    if (bits >> 24u64) == 128, (bits as i32 >> 24u8) as u32 == 4294967168u32,\n"
                          "        (wide(true, 63) >> 63) == 1, wide(false, 63) as usize == 42 {\n"
                          "        (bits & 255) as i32\n"
                          "    } else { 0 }\n"
                          "}\n")
            output = directory / "unsigned-bits"
            for compiler in (executable, native):
                for profile in ("debug", "release"):
                    run([compiler, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            for shift_case, count in (("too-wide", "4294967297u64"), ("negative", "4294967295u32 as i32")):
                path = source("unsigned-shift-" + shift_case,
                              f"fn main(): i32 {{ (84u8 >> ({count})) as i32 }}\n")
                for profile, checks, expected in (("release", "on", "trap"),
                                                   ("debug", "off", 42 if shift_case == "too-wide" else 0)):
                    run([native, "build", str(path), "-o", str(output), "--profile", profile,
                         "--overflow-checks", checks], env=llvm_env)
                    run([str(output)], expected)
            evidence["cases"].append({"name": "build-native-unsigned-bits"})
        if selected("build-native-u128"):
            path = source("build-native-u128",
                          "const HIGH: u128 = 1u128 << 127u8\n"
                          "const TOP: u128 = HIGH + (HIGH - 1)\n"
                          "const SIGN_EXTENDED: u128 = (-1i8) as u128\n"
                          "fn splat(hash: u64): u128 {\n"
                          "    let tag = (hash >> 57u64) as u128\n"
                          "    tag * 0x01010101010101010101010101010101u128\n"
                          "}\n"
                          "fn test(a: u128, divisor: u128, negative: i8): i32 {\n"
                          "    var lanes = 0x80808080808080808080808080808080u128\n"
                          "    lanes = lanes ^ splat(0xfe00000000000000u64)\n"
                          "    if lanes != a || !a != 0u128 || a / divisor != 1 ||\n"
                          "        a % divisor != divisor - 1 || negative as u128 != SIGN_EXTENDED ||\n"
                          "        a as u64 != 0xffffffffffffffffu64 || a <= HIGH { return 1 }\n"
                          "    42\n"
                          "}\n"
                          "fn main(): i32 { test(TOP, HIGH, -1) }\n")
            output = directory / "u128"
            for compiler in (executable, native):
                for profile in ("debug", "release"):
                    run([compiler, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            for case, operator, a, b, wrapping in (
                ("add", "+", "340282366920938463463374607431768211455", "1", 0),
                ("sub", "-", "0", "1", 255),
                ("mul", "*", "170141183460469231731687303715884105728", "2", 0),
                ("divide", "/", "1", "0", "trap"),
                ("remainder", "%", "1", "0", "trap"),
                ("shift", ">>", "84", "129", 42),
            ):
                path = source("u128-" + case,
                              f"fn op(a: u128, b: u128): u128 {{ a {operator} b }}\n"
                              f"fn main(): i32 {{ op({a}, {b}) as u8 as i32 }}\n")
                for profile, expected in (("debug", "trap"), ("release", wrapping)):
                    run([native, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], expected)
            for case, text, at, diagnostic in (
                ("literal", "fn wide(): u128 { 340282366920938463463374607431768211456u128 }",
                 "340282",
                 "error[type]: integer literal exceeds 128 bits"),
                ("constant", "const WIDE: u128 = 170141183460469231731687303715884105728u128 * 2",
                 "170141",
                 "error[constant]: required integer constant overflows"),
                ("foreign-parameter", 'extern "C" { fn wide(n: u128): i32 }', "u128", "error[feature]"),
                ("foreign-result", 'extern "C" { fn wide(): u128 }', "u128", "error[feature]"),
            ):
                path = source("u128-" + case, text + "\nfn main(): i32 { 0 }\n")
                rejected = run([native, "check", str(path)], 1)
                assert f"{path}:1:{text.index(at) + 1}: {diagnostic}" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-u128"})
        if selected("build-native-i128"):
            extremes = ("const MINIMUM: i128 = -170141183460469231731687303715884105728i128\n"
                        "const MAXIMUM: i128 = 170141183460469231731687303715884105727i128\n")
            path = source("build-native-i128", extremes +
                          "const HALF: i128 = MINIMUM / 2\n"
                          "fn calculate(value: i128, divisor: i128): i128 { (value >> 1u128) + value % divisor }\n"
                          "fn main(): i32 {\n"
                          "    if calculate(MINIMUM, 3) == HALF - 2 && MAXIMUM > MINIMUM &&\n"
                          "        (MAXIMUM as u128) < MINIMUM as u128 && core.mem.align_of<i128>() == 16usize { 42 } else { 1 }\n"
                          "}\n")
            output = directory / "i128"
            for compiler in (executable, native):
                for profile in ("debug", "release"):
                    run([compiler, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            path.write_text(extremes +
                            "fn rem(value: i128, divisor: i128): i128 { value % divisor }\n"
                            "fn main(): i32 { rem(MINIMUM, -1) as i32 }\n")
            for profile in ("debug", "release"):
                run([native, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                run([str(output)], "trap")
            for expression in ("MAXIMUM + 1", "MINIMUM * -1", "MINIMUM % -1", "-MINIMUM"):
                path.write_text(extremes + f"const BAD: i128 = {expression}\nfn main(): i32 {{ 0 }}\n")
                rejected = run([native, "check", str(path)], 1)
                assert f"{path}:3:19: error[constant]: required integer constant overflows" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-i128"})
        if selected("build-native-signed-widths"):
            output = directory / "signed-widths"
            for name, statuses in (
                ("scalar-operators", (0, 0)),
                ("negation-overflow", ("trap", 0)),
                ("division-overflow", ("trap", "trap")),
                ("remainder-overflow", ("trap", "trap")),
            ):
                path = ROOT / "source" / "run" / f"signed-width-{name}.mt"
                for profile, status in zip(("debug", "release"), statuses):
                    run([native, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], status)
            path = ROOT / "source" / "fail" / "unsigned-dynamic-negation.mt"
            rejected = run([native, "check", str(path)], 1)
            assert f"{path}:4:22: error[type]: operator is not available for this scalar type" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-signed-widths"})
        if selected("build-native-static-byte-slices"):
            path = source("build-native-static-byte-slices",
                          "copy type Packet { bytes: read [u8] from static }\n"
                          "fn count(keep: bool): usize {\n"
                          "    let packet = if keep { Packet(b\"a\\0\\xff\") } else { Packet(b\"\") }\n"
                          "    packet.bytes.len()\n"
                          "}\n"
                          "fn main(): i32 {\n"
                          "    if count(true) == 3 && count(false) == 0 && Packet(b\"abc\").bytes.len() == 3 { 42 } else { 0 }\n"
                          "}\n")
            output = directory / "static-byte-slices"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            llvm = directory / "static-byte-slices.ll"
            run([native, "build", str(path), "-o", str(llvm), "--emit", "llvm"], env=llvm_env)
            ir = llvm.read_text()
            assert r'private constant [3 x i8] c"\61\00\FF"' in ir, ir
            assert "private constant [0 x i8] zeroinitializer" in ir, ir
            for annotation in ("read [u8]", "mut [u8] from static", "read [u16] from static"):
                path.write_text(f"copy type Packet {{ bytes: {annotation} }}\nfn main(): i32 {{ 0 }}\n")
                rejected = run([native, "check", str(path)], 1)
                assert "error[feature]" in rejected.stderr, rejected.stderr
            path.write_text("fn main(): i32 { b\"\u00e9\".len() as i32 }\n", encoding="utf-8")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[lex]: byte text must contain only ASCII characters" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-static-byte-slices"})
        if selected("build-native-static-byte-signatures"):
            (directory / "byte_views.mt").write_text(
                "pub fn select(keep: bool, bytes: read [u8] from static): read [u8] from static {\n"
                "    if keep { bytes } else { b\"\" }\n"
                "}\n")
            path = source("build-native-static-byte-signatures",
                          "module byte_views;\n"
                          "import byte_views.select;\n"
                          "fn main(): i32 {\n"
                          "    let bytes: read [u8] from static = b\"a\\0\\xff\"\n"
                          "    let retained = select(true, bytes)\n"
                          "    if retained.len() == 3 && select(false, bytes).len() == 0 { 42 } else { 1 }\n"
                          "}\n")
            output = directory / "static-byte-signatures"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            path.write_text("fn bad(): read [u8] from static { 42u32 }\nfn main(): i32 { 0 }\n")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[type]" in rejected.stderr, rejected.stderr
            for annotation in ("read [u8] from bytes", "mut [u8] from static", "read [u16] from static"):
                path.write_text(
                    f"fn bad(bytes: read [u8] from static): {annotation} {{ bytes }}\n"
                    "fn main(): i32 { 0 }\n")
                rejected = run([native, "check", str(path)], 1)
                assert "error[feature]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-static-byte-signatures"})
        if selected("build-native-byte-index"):
            path = source("build-native-byte-index",
                          "fn choose(flag: bool, bytes: read [u8] from static, i: i32, j: usize): u8 {\n"
                          "    if flag { bytes[i] } else { bytes[j] }\n"
                          "}\n"
                          "fn main(): i32 {\n"
                          "    let array = { (b\"a\\x2a\") };\n"
                          "    let view: read [u8] from static = array;\n"
                          "    if choose(true, view, 1, 0) == array[1] { choose(false, view, 0, 1) as i32 } else { 1 }\n"
                          "}\n")
            output = directory / "byte-index"
            ir_path = directory / "byte-index.ll"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            run([native, "build", str(path), "-o", str(ir_path), "--emit", "llvm"], env=llvm_env)
            ir = ir_path.read_text()
            assert re.search(r"sext i32 .* to i64", ir) and "icmp uge i64" in ir, ir
            assert "load i8" in ir and re.search(r"phi i8 .*%checked\d+", ir), ir
            assert "@mettle_rt_panic(i32 2)" in ir, ir
            for expression in ('b""[0]', '(b"ab")[2]', '{ b"ab" }[2]', 'let array = b"ab"; array[2usize]'):
                path.write_text(f"fn main(): i32 {{ {expression} as i32 }}\n")
                for tool in (executable, native):
                    result = run([tool, "check", str(path)], 1)
                    assert "error[type]: array index is out of bounds" in result.stderr, result.stderr
            for expression in ('b"ab"[(2)]', 'b"ab"[1 + 1]', 'b"ab"[-1]',
                               'let a = b"ab"; let v: read [u8] from static = a; v[2]'):
                path.write_text(f"fn main(): i32 {{ {expression} as i32 }}\n")
                for tool in (executable, native):
                    run([tool, "build", str(path), "-o", str(output), "--profile", "release"], env=llvm_env)
                    run([str(output)], "trap")
            path.write_text('fn main(): i32 { let i: u32 = 0; b"ab"[i] as i32 }\n')
            for tool in (executable, native):
                result = run([tool, "check", str(path)], 1)
                assert "error[type]" in result.stderr, result.stderr
            evidence["cases"].append({"name": "build-native-byte-index"})
        if selected("build-native-byte-subslices"):
            path = source("build-native-byte-subslices",
                          "fn main(): i32 {\n"
                          "    var order = 0\n"
                          "    let size = if true {\n"
                          "        { order = 1; b\"a*c\" }[{ order *= 2; 1 }..={ order += 1; 1 }].len()\n"
                          "    } else { 0usize }\n"
                          "    if order != 3 || size != 1 { return 1 }\n"
                          "    if b\"a*c\"[3..=2].len() != 0 || b\"a*c\"[..].len() != 3 || b\"a*c\"[..2].len() != 2 { return 2 }\n"
                          "    b\"a*c\"[1..][0] as i32\n"
                          "}\n")
            output = directory / "byte-subslices"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            for bounds in ("2..1", "3..=3", "..=18446744073709551615usize"):
                path.write_text(f'fn main(): i32 {{ b"abc"[{bounds}].len() as i32 }}\n')
                for tool in (executable, native):
                    run([tool, "build", str(path), "-o", str(output), "--profile", "release"], env=llvm_env)
                    run([str(output)], "trap")
            path.write_text('fn main(): i32 { b"abc"[1i32..].len() as i32 }\n')
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert f"{path}:1:25: error[type]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-byte-subslices"})
        if selected("build-native-scalar-take"):
            declarations = """\
copy enum Signal { Set(i32); Skip }
"""
            path = source("build-native-scalar-take", declarations + """\
fn set(mut x: i32): Unit { x = 42 }
fn step(i: i32): i32? { if i < 2 { present(i + 1) } else { none } }
fn from_signal(signal: Signal): i32 {
    var x = 2
    match signal {
        Signal.Set(payload) => { let old = take x; x = old + take payload; },
        Signal.Skip => ()
    }
    x
}
fn value(limit: i32, stop: bool): i32 {
    var x: i32 = 0
    var i = 0
    while i < limit {
        let old = take (x)
        let previous = take old
        i += 1
        x = previous + 1
        if i < limit { continue }
        break
    }
    i = 0
    while let present(next) = step(i) { i = take next }
    if i != 2 { return 1 }
    if stop { return take x }
    x = {
        let old = take x
        let _ = x
        old + 1
    }
    { let x = true; let _ = take x; }
    set(mut x)
    x
}
fn main(): i32 {
    if value(2, true) != 2 { return 1 }
    if from_signal(Signal.Set(40)) != 42 || from_signal(Signal.Skip) != 2 { return 1 }
    value(2, false)
}
""")
            output = directory / "scalar-take"
            for tool in (executable, native):
                run([tool, "check", str(path)])
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            for body, failing in (
                ("var x = 2; if flag { let _ = take x }; x", "x"),
                ("var x = 2; while flag { let _ = take x; continue }; 42", "x; continue"),
                ("var x = 2; loop { let _ = take x; break }; x", "x"),
                ("var x = 2; let _ = take x; x = x + 1; 42", "x + 1"),
                ("var x = 2; x += take x; 42", "x +="),
                ("var x = 2; let _ = take x; set(mut x); 42", "x)"),
            ):
                declaration = f"fn value(flag: bool): i32 {{ {body} }}"
                path.write_text(f"fn set(mut x: i32): Unit {{ x = 42 }}\n{declaration}\n"
                                "fn main(): i32 { value(false) }\n")
                column = declaration.rindex(failing) + 1
                for tool in (executable, native):
                    result = run([tool, "check", str(path)], 1)
                    assert re.search(rf"{re.escape(str(path))}:2:{column}: error\[ownership\]: binding .*may have been moved",
                                     result.stderr), result.stderr
            path.write_text(declarations + """\
fn value(signal: Signal): i32 {
    var x = 42
    match signal { Signal.Set(_) => (), Signal.Skip => { let _ = take x; } }
    x
}
fn main(): i32 { value(Signal.Set(0)) }
""")
            for tool in (executable, native):
                result = run([tool, "check", str(path)], 1)
                assert f"{path}:5:5: error[ownership]:" in result.stderr, result.stderr
            evidence["cases"].append({"name": "build-native-scalar-take"})
        if selected("build-native-borrowed-byte-parameters"):
            path = source("build-native-borrowed-byte-parameters", """\
fn score(b: [u8]): i32 { b[0] as i32 + b.len() as i32 }
fn forward(read b: [u8], use_input: bool): i32 {
    let tail = read b[1usize..]
    let selected = if use_input { tail } else { read b"A"[..] }
    score(read selected)
}
fn main(): i32 { forward(b"X(", true) + forward(b"XY"[..], false) - 65 }
""")
            output = directory / "borrowed-byte-parameters"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            path = source("build-native-borrowed-byte-static-escape", """\
fn leak(read b: [u8]): read [u8] from static { read b[1usize..] }
fn main(): i32 { 0 }
""")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert f"{path}:1:46: error[region]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-borrowed-byte-parameters"})
        if selected("build-native-fixed-byte-views"):
            path = source("build-native-fixed-byte-views", """\
fn score(read bytes: [u8]): i32 {
    if bytes.len() == 0usize { return 0 }
    bytes[0] as i32 + bytes.len() as i32
}
fn forward(read array: [u8; 2]): i32 { score(read array[..=0usize]) }
fn start(mut array: [u8; 2]): usize { array[0] = 37u8; 0usize }
fn main(): i32 {
    var array = [1u8, 0u8]
    let empty: [u8; 0] = [0u8; 0]
    let before = score(array)
    let changed = score(array[start(mut array)..=0usize])
    if forward(array) != changed { return 1 }
    before + changed + score(array[1usize..]) + score(empty[..])
}
""")
            output = directory / "fixed-byte-views"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            path.write_text("""\
fn overwrite(read bytes: [u8], mut array: [u8; 2]): i32 {
    array[0] = 0u8
    bytes[0] as i32
}
fn main(): i32 { var array = [1u8, 2u8]; overwrite(array, mut array) }
""")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert f"{path}:5:63: error[ownership]: access or storage conflicts with a live read loan" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-fixed-byte-views"})
        if selected("check-native-format-positions"):
            path = source("check-native-format-positions", """\
copy type Message { value: i32 }
fn output(message: format Message): i32 { 42 }
fn main(): i32 { 0 }
""")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert f"{path}:2:11: error[signature]: a 'format' parameter must have type core.fmt.Message" in rejected.stderr, rejected.stderr
            path.write_text('fn main(): i32 { let _ = f"{42}"; 0 }\n')
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[type]: an f-string can only be passed to a 'format' parameter" in rejected.stderr, rejected.stderr
            path.write_text("""\
import core.fmt.Message
fn sink<region r>(message: format Message<region r>): i32 { 42 }
fn relay(message: format Message): i32 { sink(({ (message) })) }
fn main(): i32 { 0 }
""")
            run([executable, "check", str(path)], env=llvm_env)
            library = directory / "format-forward-library"
            core = library / "core"
            core.mkdir(parents=True)
            (core / "module.mt").write_text("pub module fmt\n")
            (core / "fmt.mt").write_text("""\
copy type Field { code: i32 }
pub copy type Message<region r> { fields: read [Field] from r }
""")
            output = directory / "format-forward.ll"
            run([native, "build", str(path), "--library-dir", str(library), "--emit", "llvm", "-o", str(output)], env=llvm_env)
            assert re.search(r"call i32 @mettle\.[\d.]+\(%mettle\.product\.[\d.]+ ", output.read_text())
            evidence["cases"].append({"name": "check-native-format-positions"})
        if selected("build-native-generic-format-parameter"):
            library = directory / "generic-format-library"
            core = library / "core"
            core.mkdir(parents=True)
            (core / "module.mt").write_text("pub module fmt\npub module text\n")
            (core / "text.mt").write_text("pub type Text { bytes: [u8] }\n")
            (core / "fmt.mt").write_text("""\
import super.text.Text
pub copy type Message<region r> { bytes: read [u8] from r }
pub unsafe fn literal<region r>(read tail: Text from r): Message<region r> {
    Message(tail.as_bytes())
}
""")
            program = """\
import core.fmt.Message
copy type Cursor { offset: i32 }
fn inspect<T>(mut cursor: T, message: format Message): bool { true }
fn main(): i32 {
    var cursor = Cursor(42)
    if inspect(mut cursor, f"literal") { cursor.offset } else { 0 }
}
"""
            path = source("build-native-generic-format-parameter", program)
            output = directory / "generic-format"
            for tool, options in ((executable, []), (native, ["--library-dir", str(library)])):
                run([tool, "build", str(path), "-o", str(output), *options], env=llvm_env)
                run([str(output)], 42)
            for text, diagnostic in (
                (program.replace("import core.fmt.Message", "copy type Message { count: i32 }"),
                 "error[signature]: a 'format' parameter must have type core.fmt.Message"),
                ("""\
import core.fmt.Message
fn escape<T>(mut cursor: T, message: format Message): bool { return message }
""", "error[type]: a 'format' parameter can only be forwarded"),
            ):
                path.write_text(text)
                for tool, options in ((executable, []), (native, ["--library-dir", str(library)])):
                    rejected = run([tool, "check", str(path), *options], 1, env=llvm_env)
                    assert diagnostic in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-generic-format-parameter"})
        if selected("build-native-outer-region-products"):
            helpers = """\
copy type Piece { code: i32 }
copy type Field { prefix: Piece; meta: usize }
copy type Message<region r> { fields: read [Field] from r; tail: Piece }
fn message<region r>(read fields: [Field] from r, tail: Piece): Message<region r> {
    Message(read fields, tail)
}
fn render<region r>(message: Message<region r>, adjustment: i32): i32 throws u8 {
    if message.fields.len() != 2 { throw 1u8 }
    let first = message.fields[0]
    let second = message.fields[1]
    first.prefix.code + second.prefix.code + first.meta as i32 + message.tail.code + adjustment
}
fn digit(mut order: i32, pos: i32, value: i32): i32 {
    order = order * 10 + pos
    value
}
"""
            path = source("build-native-outer-region-products", helpers + """\
fn inspect(): i32 throws u8 {
    var order = 0
    let total = try render(message(read [Field(Piece(digit(mut order, 1, 15)), 1),
                                         Field(Piece(digit(mut order, 2, 19)), 0)],
                                   Piece(digit(mut order, 3, 5))),
                           if order == 123 { digit(mut order, 4, 2) } else { 0 })
    if order != 1234 { throw 2u8 }
    total
}
fn main(): i32 {
    match (capture inspect()) { success(total) => total, failure(code) => code as i32 }
}
""")
            output = directory / "outer-region-products"
            for tool in (executable, native):
                run([tool, "check", str(path)])
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            path.write_text(helpers + """\
fn main(): i32 {
    let value = message(read [Field(Piece(1), 0)], Piece(2))
    match (capture render(value, 3)) { success(total) => total, failure(code) => code as i32 }
}
""")
            line = helpers.count("\n") + 2
            for tool, column, phase in ((executable, 5, "ownership"), (native, 25, "region")):
                rejected = run([tool, "check", str(path)], 1)
                assert f"{path}:{line}:{column}: error[{phase}]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-outer-region-products"})
        if selected("build-native-region-products"):
            record = "copy type Frame<region r> { fields: read [u8] from r; tail: usize }\n"
            constructor = """\
fn frame<region r>(tail: usize, read bytes: [u8] from r): Frame<region r> {
    if tail == 0 { Frame(b"*", tail) } else { Frame(read bytes, tail) }
}
"""
            path = source("build-native-region-products", record + constructor + """\
fn forward<region r>(read bytes: [u8] from r, tail: usize): Frame<region r> {
    return frame(tail, read bytes[1..])
}
fn fixed(): Frame<region static> { Frame(b"*", 0) }
fn inspect(read bytes: [u8]): i32 {
    let value = forward(bytes, 2)
    if value.fields.len() != 2 || value.tail != 2 { return 1 }
    if fixed().fields[0] != 42 || frame(0, bytes).fields[0] != 42 { return 2 }
    value.fields[0] as i32 + value.tail as i32
}
fn main(): i32 { inspect(b"x(y") }
""")
            output = directory / "region-products"
            for tool in (executable, native):
                run([tool, "check", str(path)])
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            for prefix, definition, body, phase in (
                (record, "fn leak<region r>(read bytes: [u8] from r, read other: [u8]): Frame<region r> {",
                 "Frame(read other, 0)", "region"),
                (record + constructor, "fn leak(read bytes: [u8]): Frame<region static> {",
                 "frame(0, bytes)", "region"),
                (record + record.replace("Frame", "Twin"), "fn leak<region r>(read bytes: [u8] from r): Frame<region r> {",
                 "Twin(read bytes, 0)", "type"),
            ):
                path.write_text(f"{prefix}{definition}\n    {body}\n}}\nfn main(): i32 {{ 0 }}\n")
                line = prefix.count("\n") + 1
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert f"{path}:{line}:{len(definition)}: error[{phase}]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-region-products"})
        if selected("build-native-product-array-arguments"):
            helpers = """\
copy type Tiny { n: u8 }
copy type Twin { n: u8 }
copy type Wide { tag: u8; n: u64 }
fn digit(mut order: i32, n: i32): i32 {
    order = order * 10 + n
    n
}
fn tiny(read xs: [Tiny]): i32 { xs[0].n as i32 * 10 + xs[1].n as i32 }
fn first(read xs: [Wide]): i32 { xs[0].tag as i32 + xs[0].n as i32 }
fn inspect(a: i32, read xs: [Wide], b: i32, read ys: [Tiny]): i32 {
    if xs.len() != 2 || ys.len() != 2 { return 0 }
    a + first(read xs[..1]) + first(read xs[1..]) + b + tiny(ys)
}
"""
            path = source("build-native-product-array-arguments", helpers + """\
fn main(): i32 {
    var order = 0
    let score = inspect(digit(mut order, 1),
        [if digit(mut order, 2) == 2 { Wide(7, 1000) } else { Wide(0, 0) },
         Wide(8, digit(mut order, 3) as u64)],
        digit(mut order, 4),
        (read [Tiny(digit(mut order, 5) as u8), Tiny(digit(mut order, 6) as u8)]))
    if order != 123456 || score != 1079 { return 1 }
    var i = 0
    while i < 10000 {
        if tiny([Tiny(4), Tiny(2)]) != 42 { return 2 }
        i += 1
    }
    42
}
""")
            output = directory / "product-array-arguments"
            for tool in (executable, native):
                run([tool, "check", str(path)])
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            artifact = output.with_suffix(".ll")
            run([native, "build", str(path), "--emit", "llvm", "-o", str(artifact)], env=llvm_env)
            emitted = artifact.read_text()
            array_slots = re.findall(r"^  %[^ ]+ = alloca \[2 x %mettle\.product\.\d+\.\d+\]", emitted, re.M)
            assert len(array_slots) == 3, emitted
            for slot in array_slots:
                before, _ = emitted.split(slot, 1)
                assert re.findall(r"^b(\d+):$", before, re.M)[-1] == "0", emitted
            for code, frozen, selfhosted in (
                ("fn main(): i32 { tiny([Twin(3), Tiny(4)]) }\n", (33, "type"), (24, "type")),
                ("fn leak(): read [Tiny] from static { read [Tiny(4)][..] }\n"
                 "fn main(): i32 { 0 }\n", (36, "region"), (12, "feature")),
                ("fn main(): i32 { let xs = [Tiny(4), Tiny(2)]; tiny(xs) }\n", None, (27, "feature")),
            ):
                path.write_text(helpers + code)
                line = helpers.count("\n") + 1
                for tool, diagnostic in ((executable, frozen), (native, selfhosted)):
                    rejected = run([tool, "check", str(path)], int(diagnostic is not None))
                    if diagnostic:
                        column, phase = diagnostic
                        assert f"{path}:{line}:{column}: error[{phase}]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-product-array-arguments"})
        if selected("build-native-borrowed-product-parameters"):
            helpers = """\
copy type Span { source: u32; begin: u32; end: u32 }
copy type Origin { start: usize; spelling: Span; invocation: Span?; reference: bool }
fn score(xs: [Origin]): i32 {
    let first = xs[0usize]
    while let present(site) = first.invocation {
        return (site.end - site.begin) as i32 + xs.len() as i32
    }
    0
}
fn probe(read xs: [Origin], index: i32): i32 {
    let value = xs[index]
    let tail = read xs[1usize..=1usize]
    let chosen = if value.reference { tail } else { read xs[1usize..] }
    score(read chosen) + value.start as i32
}
"""
            path = source("build-native-borrowed-product-parameters", helpers + """\
fn main(): i32 {
    let span = Span(1u32, 2u32, 35u32)
    let items = [Origin(8usize, span, none, true), Origin(90usize, span, present(span), false)]
    probe(read items[..], 0)
}
""")
            output = directory / "borrowed-product-parameters"
            run([executable, "build", str(path), "-o", str(output)], env=llvm_env)
            run([str(output)], 42)

            path.write_text(helpers + "fn main(): i32 { 0 }\n")
            artifact = directory / "borrowed-product-parameters.ll"
            run([native, "build", str(path), "--emit", "llvm", "-o", str(artifact)], env=llvm_env)
            emitted = artifact.read_text()
            shape = re.search(r"^(%mettle\.product\.\d+\.\d+) = type "
                              r"\{i64, (%mettle\.product\.\d+\.\d+), \{ i32, \2 \}, i1\}$", emitted, re.M)
            entry = re.search(r"^define internal i32 (@[\w.]+)\(\{ ptr, i64 \} %p0, i32 %p1\)", emitted, re.M)
            assert shape and entry, emitted
            origin, span = shape.groups()
            (probe,) = entry.groups()
            emitted = emitted.replace("define i32 @main()", "define internal i32 @slice.original()", 1)
            for index in (0, -1, 2):
                artifact.write_text(emitted + f"""
define i32 @main() {{
entry:
  %items = alloca [2 x {origin}]
  %next = getelementptr [2 x {origin}], ptr %items, i32 0, i32 1
  store {origin} {{ i64 8, {span} {{ i32 1, i32 2, i32 35 }}, {{ i32, {span} }} zeroinitializer, i1 true }}, ptr %items
  store {origin} {{ i64 90, {span} zeroinitializer, {{ i32, {span} }} {{ i32 1, {span} {{ i32 1, i32 2, i32 35 }} }}, i1 false }}, ptr %next
  %view = insertvalue {{ ptr, i64 }} {{ ptr null, i64 2 }}, ptr %items, 0
  %answer = call i32 {probe}({{ ptr, i64 }} %view, i32 {index})
  ret i32 %answer
}}
""")
                run([str(llvm / "clang++"), f"--ld-path={llvm / 'ld.lld'}", "-Wno-override-module",
                     "-O2", str(artifact), str(runtime), "-o", str(output)], env=llvm_env)
                run([str(output)], 42 if index == 0 else "trap")
            for extra, native_phase in (
                ("copy type Other { start: usize; spelling: Span; invocation: Span?; reference: bool }\n"
                 "fn wrong(read xs: [Other]): i32 { score(xs) }\n", "type"),
                ("fn wrong(read xs: [Origin]): read [Origin] from static { read xs[..] }\n", "feature"),
                ("fn wrong(read xs: [Origin], replacement: Origin): Unit { xs[0] = replacement }\n", "feature"),
            ):
                path.write_text(helpers + extra + "fn main(): i32 { 0 }\n")
                run([executable, "check", str(path)], 1)
                rejected = run([native, "check", str(path)], 1)
                assert f"error[{native_phase}]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-borrowed-product-parameters"})
        if selected("build-native-required-constants"):
            (directory / "const_values.mt").write_text(
                "pub const WIDTH: u16 = 65535\npub const ENABLED: bool = true\n")
            (directory / "const_exports.mt").write_text(
                "pub import super.const_values.{ WIDTH as LIMIT, ENABLED }\n")
            path = source("build-native-required-constants",
                          "module const_values;\nmodule const_exports;\n"
                          "import const_exports.{ LIMIT as WIDTH, ENABLED }\n"
                          "const ANSWER: i16 = NEXT + 1\nconst NEXT: i16 = 41\n"
                          "const VALID: bool = ENABLED && (WIDTH == 65535 || 1 / 0 == 0)\n"
                          "fn main(): i32 {\n"
                          "    let WIDTH = 0u16\n"
                          "    if VALID && WIDTH == 0 { ANSWER as i32 } else { 0 }\n"
                          "}\n")
            output = directory / "required-constants"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output), "--profile", "release"], env=llvm_env)
                run([str(output)], 42)
            path.write_text("const UNUSED: u16 = 65535 + 1\nfn main(): i32 { 0 }\n")
            for tool in (executable, native):
                rejected = run([tool, "build", str(path), "-o", str(output), "--profile", "release"], 1, env=llvm_env)
                assert f"{path}:1:21: error[constant]: required integer constant overflows" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-required-constants"})
        if selected("build-native-static-text-constants"):
            (directory / "text_values.mt").write_text(
                "import core.text.Text\n"
                "pub const LABEL: read Text from static = (LITERAL)\n"
                'const LITERAL: read Text from static = "\\u{e9}\\n"\n')
            path = source("build-native-static-text-constants",
                          "module text_values;\nimport core.text.Text\nimport text_values.LABEL\n"
                          "const ALIAS: read Text from static = LABEL\n"
                          "fn banner(): read Text from static { ALIAS }\n"
                          "fn main(): i32 {\n"
                          "    let bytes = banner().as_bytes()\n"
                          "    if bytes.len() == 3usize && bytes[0] == 195u8 && bytes[1] == 169u8 && bytes[2] == 10u8 { 42 } else { 1 }\n"
                          "}\n")
            library = directory / "static-text-constant-library"
            core = library / "core"
            core.mkdir(parents=True)
            (core / "module.mt").write_text("pub module text\n")
            (core / "text.mt").write_text("pub type Text { bytes: [u8] }\n")
            output = directory / "static-text-constants"
            for tool, options in ((executable, []), (native, ["--library-dir", str(library)])):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "-o", str(output), "--profile", profile, *options], env=llvm_env)
                    run([str(output)], 42)
            path.write_text(
                "import core.text.Text\n"
                "const FIRST: read Text from static = SECOND\n"
                "const SECOND: read Text from static = FIRST\n"
                "fn main(): i32 { 0 }\n")
            for tool, options, diagnostic in (
                (executable, [], ":2:1: error[constant]: cycle in required static initialization"),
                (native, ["--library-dir", str(library)], ":3:39: error[constant]: cycle in required constant"),
            ):
                rejected = run([tool, "check", str(path), *options], 1)
                assert f"{path}{diagnostic}" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-static-text-constants"})
        if selected("build-native-fixed-array-constants"):
            (directory / "array_values.mt").write_text(
                "const BASE: i32 = 40\npub const VALUES: [i32; 2] = [-1, BASE + 2]\n")
            declarations = ("module array_values;\nimport array_values.VALUES\n"
                            "fn at(index: i32): i32 { VALUES[index] }\n")
            path = source("build-native-fixed-array-constants", declarations +
                          "const INDEX: usize = 1\nconst EXPECTED: i32 = VALUES[INDEX]\n"
                          "fn main(): i32 { if at(0) == -1 { at(1) + EXPECTED - 42 } else { 1 } }\n")
            output = directory / "fixed-array-constants"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output), "--profile", "debug"], env=llvm_env)
                run([str(output)], 42)
            path.write_text(declarations + "fn main(): i32 { at(-1) }\n")
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output), "--profile", "release"], env=llvm_env)
                run([str(output)], "trap")
            for initializer, index, line, diagnostic in (
                ("[41 + 1]", 1, "2:25", "error[type]: array index is out of bounds"),
                ("[41 + 1, 0]", 0, "1:26", "error[constant]: constant aggregate length does not match"),
                ("[VALUES[0]]", 0, "1:1", "error[constant]: cycle in required static initialization"),
            ):
                path.write_text(f"const VALUES: [i32; 1] = {initializer}\nfn main(): i32 {{ VALUES[{index}] }}\n")
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert f"{path}:{line}: {diagnostic}" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-fixed-array-constants"})
        if selected("build-native-static-array-byte-view"):
            declarations = """\
static EMPTY: [u8; 0] = []
static BYTES: [u8; 2] = [17u8, 25u8]
"""
            path = source("build-native-static-array-byte-view", declarations + """\
fn length(read bytes: [u8]): usize { bytes.len() }
fn first(read bytes: [u8]): u8 { bytes[0] }
fn main(): i32 {
    if length(EMPTY) == 0usize && length(BYTES) == 2usize {
        (first(BYTES) + BYTES[1]) as i32
    } else { 1 }
}
""")
            output = directory / "static-array-byte-view"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            path.write_text(declarations + """\
fn change(mut bytes: [u8]): Unit { bytes[0] = 9u8 }
fn main(): i32 { change(mut BYTES); 0 }
""")
            for tool in (executable, native):
                assert "error[ownership]" in run([tool, "check", str(path)], 1).stderr
            evidence["cases"].append({"name": "build-native-static-array-byte-view"})
        if selected("build-native-runtime-scalar-arrays"):
            path = source("build-native-runtime-scalar-arrays",
                          "fn next(mut n: i32): i32 { n += 1; n }\n"
                          "fn last(read values: [i32; 3]): i32 { values[2] }\n"
                          "fn add_at(mut values: [i32; 3], index: usize): Unit { values[index] += last(values) }\n"
                          "fn large(value: i32, index: usize): i32 {\n"
                          "    var storage = [value; 65536]\n"
                          "    storage[index] += 1\n"
                          "    storage[65535]\n"
                          "}\n"
                          "fn main(): i32 {\n"
                          "    var n = 0\n"
                          "    let empty: [i32; 0] = [next(mut n); 0]\n"
                          "    var values: [i32; 3] = [next(mut n); 3]\n"
                          "    let previous = values\n"
                          "    values[next(mut n) - 3] = next(mut n)\n"
                          "    var i: usize = 0\n"
                          "    while i < 3 { values[i] += 1; i += 1 }\n"
                          "    add_at(values, 0)\n"
                          "    let order = [next(mut n), next(mut n)]\n"
                          "    if n == 6 && order[0] == 5 && order[1] == 6 && previous[1] == 2 &&\n"
                          "        values[0] == 6 && values[1] == 4 && values[2] == 3 { large(41, 65535) } else { 1 }\n"
                          "}\n")
            output = directory / "runtime-scalar-arrays"
            for profile in ("debug", "release"):
                for tool in (executable, native):
                    run([tool, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            path.write_text("fn at(i: i32): i32 { let values = [42; 2]; values[i] }\nfn main(): i32 { at(-1) }\n")
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output), "--profile", "release"], env=llvm_env)
                run([str(output)], "trap")
            path.write_text("fn main(): i32 { let values = [42; 2]; values[2] }\n")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert f"{path}:1:47: error[type]: array index is out of bounds" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-runtime-scalar-arrays"})
        if selected("build-native-rotate-wrapping"):
            path = source("build-native-rotate-wrapping",
                          "const HIGH: u128 = 1u128.rotate_right(129u32)\n"
                          "const WRAP: i8 = 127i8.wrapping_add(1i8)\n"
                          "const BIT_LENGTH: u64 = 0x2000000000000005u64.wrapping_mul(8u64)\n"
                          "fn narrow(value: u8, count: u32): u8 { value.rotate_right(count) }\n"
                          "fn wide(value: u128, count: u32): u128 { value.rotate_right(count) }\n"
                          "fn add(value: i8): i8 { value.wrapping_add(1i8) }\n"
                          "fn bit_length(bytes: u64): u64 { bytes.wrapping_mul(8u64) }\n"
                          "fn main(): i32 {\n"
                          "    if narrow(1, 257) == 128 && narrow(7, 0) == 7 && wide(1, 129) == HIGH &&\n"
                          "        HIGH == 1u128 << 127 && add(127) == WRAP && WRAP == -128i8 &&\n"
                          "        bit_length(0x2000000000000005u64) == BIT_LENGTH && BIT_LENGTH == 40u64 { 42 } else { 1 }\n"
                          "}\n")
            output = directory / "rotate-wrapping"
            for profile in ("debug", "release"):
                for tool in (executable, native):
                    run([tool, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            evidence["cases"].append({"name": "build-native-rotate-wrapping"})
        if selected("build-native-integer-bits"):
            path = source("build-native-integer-bits",
                          "copy type Width { BITS: u32 }\n"
                          "const WIDE: u32 = u128.BITS;\n"
                          "const LOW: i128 = i128.MIN;\n"
                          "const HIGH: u128 = u128.MAX;\n"
                          "fn bits(): u32 { u8.BITS + i16.`BITS` }\n"
                          "fn main(): i32 {\n"
                          "    let u8 = Width(42);\n"
                          "    if WIDE == 128, bits() == 24, LOW == -170141183460469231731687303715884105728i128,\n"
                          "       !HIGH == 0u128, i8.MAX == 127i8, u16.MIN == 0u16 { u8.BITS as i32 } else { 1 }\n"
                          "}\n")
            output = directory / "integer-bits"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            evidence["cases"].append({"name": "build-native-integer-bits"})
        if selected("build-native-scalar-generics"):
            (directory / "generic_left.mt").write_text(
                "pub fn select<T>(again: bool, take x: T, take y: T): T {\n"
                "    if again { select<T>(false, x, y) } else { take x }\n"
                "}\n")
            (directory / "generic_right.mt").write_text(
                "pub fn select<T>(again: bool, take x: T, take y: T): T {\n"
                "    if again { return select<T>(false, take x, take y) } else { take y }\n"
                "}\n")
            path = source("build-native-scalar-generics",
                          "module generic_left;\nmodule generic_right;\n"
                          "import generic_left.select as first;\n"
                          "fn id(n: i32): i32 { n }\n"
                          "fn main(): i32 {\n"
                          "    let nested = id(id(id(id(id(id(id(id(id(id(id(id(42))))))))))));\n"
                          "    let wide = 1u128 << 100u8;\n"
                          "    if first<u128>(true, 1u128 << 100u8, 0u128) == wide,\n"
                          "       generic_left.select<u128>(false, 1u128 << 100u8, 0u128) == wide,\n"
                          "       first<u8>(true, 42u8, 0u8) == 42,\n"
                          "       generic_right.select<u8>(true, 0u8, 42u8) == 42,\n"
                          "       generic_right.select<bool>(false, false, true) { nested } else { 1 }\n"
                          "}\n")
            output = directory / "scalar-generics"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            for declaration, phase in (
                ("fn bad<T>(x: T): T { x }", r"(?:type|ownership)"),
                ("fn bad<T>(take x: T): T { if true { take x } else { false } }", "type"),
                ("fn bad<T>(take x: bool, y: bool): bool { if x { bad<T>(x, x) } else { false } }",
                 "ownership"),
            ):
                path.write_text(declaration + "\nfn main(): i32 { 42 }\n")
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert re.search(rf":1:\d+: error\[{phase}\]: ", rejected.stderr), rejected.stderr
            path.write_text("fn id<T>(take x: T): T { take x }\nfn main(): i32 { id<u8>(42) as i32 }\n")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert ":2:25: error[type]: conflicting inferred generic arguments" in rejected.stderr, rejected.stderr
            path.write_text("fn id<T>(take x: T): T { take x }\n"
                            "fn main(): i32 { let n = 42; let a = id<i32>((n)); a + n }\n")
            frozen_rejected = run([executable, "check", str(path)], 1)
            assert "error[ownership]" in frozen_rejected.stderr, frozen_rejected.stderr
            native_rejected = run([native, "check", str(path)], 1)
            assert "error[feature]: native generic calls cannot yet move from a caller's place" in native_rejected.stderr
            evidence["cases"].append({"name": "build-native-scalar-generics"})
        if selected("build-native-generic-outcome"):
            path = source("build-native-generic-outcome", """\
                type Packet { code: i32 }
                type Fault { code: i32 }

                fn unwrap<T>(take result: Outcome<T, Fault>): T throws Fault {
                    match take result {
                        success(result) => take result,
                        failure(issue) => { throw take issue }
                    }
                }

                fn produce(failed: bool): Packet throws Fault {
                    if failed { throw Fault(17) }
                    Packet(25)
                }

                fn with_optional(): Packet? throws Fault {
                    present(try unwrap(capture produce(false)))
                }

                fn forward(failed: bool): Packet? throws Fault {
                    if failed { return present(try unwrap(capture produce(true))) }
                    try unwrap(capture with_optional())
                }

                fn main(): i32 {
                    let a = match take capture forward(false) {
                        success(value) => match take value {
                            present(packet) => packet.code,
                            none => 3
                        },
                        failure(_) => 1
                    }
                    let b = match take capture forward(true) {
                        success(_) => 2,
                        failure(issue) => issue.code
                    }
                    a + b
                }
                """)
            output = directory / "generic-outcome"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            path.write_text(
                "fn first<T>(take a: T, take b: T): T { take a }\n"
                "fn bad<T>(take result: Outcome<T, i32>): T throws i32 {\n"
                "    match take result {\n"
                "        success(value) => first<T>(take value, take value),\n"
                "        failure(issue) => { throw issue }\n"
                "    }\n"
                "}\n"
                "fn main(): i32 { 42 }\n"
            )
            rejected = run([native, "check", str(path)], 1)
            assert ":4:53: error[ownership]: generic binding has already been moved" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-generic-outcome"})
        if selected("build-native-concrete-generic-parameters"):
            path = source("build-native-concrete-generic-parameters", """\
                type Path { bytes: [u8] }
                copy type PathKey { id: usize }
                copy type Range { begin: u32; end: u32 }
                copy enum Phase { Io }

                fn resolve<T>(take input: Outcome<T, i32>, read path: Path, span: Range, phase: Phase): T throws i32 {
                    match take input {
                        success(value) => take value,
                        failure(issue) => { throw issue }
                    }
                }

                fn forward(read path: Path): i32 throws i32 {
                    let input: Outcome<i32, i32> = success(42)
                    try resolve(take input, path, Range(0, 0), Phase.Io)
                }

                fn resolve_key<T>(take input: Outcome<T, i32>, read key: PathKey, span: Range, phase: Phase): T throws i32 {
                    match take input {
                        success(value) => take value,
                        failure(issue) => { throw issue }
                    }
                }

                fn main(): i32 {
                    let path = PathKey(0usize)
                    let input: Outcome<i32, i32> = success(42)
                    match capture resolve_key(take input, path, Range(0, 0), Phase.Io) {
                        success(value) => value,
                        failure(_) => 1
                    }
                }
                """)
            output = directory / "concrete-generic-parameters"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            for body in (
                "fn inspect(take input: Outcome<i32, i32>): i32 {\n"
                "    let first = match take input { success(x) => x, failure(e) => e }\n"
                "    first + match input { success(x) => x, failure(e) => e }\n"
                "}\nfn main(): i32 { 42 }\n",
                "fn inspect(take input: Outcome<i32, i32>): i32 {\n"
                "    match take input { success(x) => x, failure(e) => e }\n"
                "}\nfn main(): i32 {\n"
                "    let input: Outcome<i32, i32> = success(21)\n"
                "    inspect(take input) + inspect(take input)\n"
                "}\n",
                "copy type PathKey { id: usize }\n"
                "fn invalid<T>(read key: PathKey): PathKey { take key }\n"
                "fn main(): i32 { 42 }\n",
            ):
                path.write_text(body)
                for tool in (executable, native):
                    rejected = run([tool, "check", str(path)], 1)
                    assert "error[ownership]" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-concrete-generic-parameters"})
        if selected("build-native-symbolic-type-identity"):
            path = source("build-native-symbolic-type-identity",
                          "copy type First {}\ncopy type Second {}\n"
                          "pub copy type TypeId { value: u64 }\n"
                          "pub const fn type_id<T: Static + unsized>(): TypeId { TypeId(core.intrinsics.type_id<T>()) }\n"
                          "extend TypeId {\n"
                          "    pub static const fn of<T: Static + unsized>(): TypeId { type_id<T>() }\n"
                          "}\n"
                          "const fn relay<T: Static + unsized>(): TypeId { TypeId.of<T>() }\n"
                          "const FIRST: u64 = core.intrinsics.type_id<First>()\n"
                          "const DIFFERENT: bool = core.intrinsics.type_id<First>() != core.intrinsics.type_id<Second>()\n"
                          "const SLICE: u64 = core.intrinsics.type_id<[u8]>()\n"
                          "fn token(): u64 { core.intrinsics.type_id<First>() }\n"
                          "fn main(): i32 {\n"
                          "    if DIFFERENT && FIRST == token() && FIRST == TypeId.of<First>().value &&\n"
                          "        FIRST != TypeId.of<Second>().value && SLICE == relay<[u8]>().value &&\n"
                          "        SLICE != TypeId.of<u8>().value && SLICE != TypeId.of<[u16]>().value { 42 } else { 1 }\n"
                          "}\n")
            output = directory / "symbolic-type-identity"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            path.write_text("const BAD: u64 = core.intrinsics.type_id<u8>() + 1u64\nfn main(): i32 { 0 }\n")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "type identities support equality comparisons only" in rejected.stderr, rejected.stderr
            path.write_text("""\
copy type Factory {}
extend Factory { static fn build<T>(): bool { true } }
const fn bad<T>(): bool { Factory.build<T>() }
const BAD: bool = bad<u8>()
fn main(): i32 { if BAD { 42 } else { 1 } }
""")
            for tool, phase in ((executable, "constant"), (native, "type")):
                rejected = run([tool, "check", str(path)], 1)
                assert ":3:" in rejected.stderr and f"error[{phase}]:" in rejected.stderr and "const" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-symbolic-type-identity"})
        if selected("build-native-generic-static-text-result"):
            path = source("build-native-generic-static-text-result", """\
import core.text.Text
pub fn type_name<T: unsized>(): read Text from static {
    core.intrinsics.type_name<T>()
}
pub fn type_name_of_val<T: unsized>(read value: T): read Text from static {
    type_name<T>()
}
fn relay<T: unsized>(): read Text from static { type_name<T>() }
fn fallback<T>(): read Text from static { "static" }
fn borrowed(read bytes: [u8]): bool {
    type_name_of_val(bytes).len() == type_name<[u8]>().len()
}
fn main(): i32 {
    let slice = relay<[u8]>().as_bytes()
    let byte = relay<u8>().as_bytes()
    var value = 7u8
    if slice.len() > byte.len() && byte.len() > 0usize && fallback<u8>().len() == 6usize &&
        type_name_of_val(read value).len() == byte.len() && type_name_of_val(mut value).len() == byte.len() && borrowed(slice) &&
        type_name_of_val<Text>("borrow").len() == type_name<Text>().len() { 42 } else { 1 }
}
""")
            library = directory / "generic-static-text-library"
            core = library / "core"
            core.mkdir(parents=True)
            (core / "module.mt").write_text("pub module text\n")
            (core / "text.mt").write_text("pub type Text { bytes: [u8] }\n")
            output = directory / "generic-static-text-result"
            for tool, options in ((executable, []), (native, ["--library-dir", str(library)])):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "-o", str(output), "--profile", profile, *options], env=llvm_env)
                    run([str(output)], 42)
            path.write_text("import core.text.Text\nfn wrong<T>(): read Text from static { true }\nfn main(): i32 { 0 }\n")
            for tool, options in ((executable, []), (native, ["--library-dir", str(library)])):
                rejected = run([tool, "check", str(path), *options], 1)
                assert ":2:" in rejected.stderr and "error[type]:" in rejected.stderr, rejected.stderr
            for text in ("""\
fn same<T: unsized>(read first: T, read second: T): bool { true }
fn main(): i32 { if same(1u8, 1i8) { 0 } else { 1 } }
""", """\
fn sized<T>(read value: T): bool { true }
fn main(): i32 { if sized("unsized") { 0 } else { 1 } }
"""):
                path.write_text(text)
                for tool, options in ((executable, []), (native, ["--library-dir", str(library)])):
                    rejected = run([tool, "check", str(path), *options], 1)
                    assert ":2:" in rejected.stderr and "error[type]:" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-generic-static-text-result"})
        if selected("build-native-integer-methods"):
            path = source("build-native-integer-methods",
                          "fn narrow(a: i8, b: i8): u32 { a.wrapping_sub(b).trailing_zeros() }\n"
                          "fn middle(a: i16): u32 { a.trailing_zeros() }\n"
                          "fn word(a: u32): u32 { a.trailing_zeros() }\n"
                          "fn wide(a: i64): u32 { a.trailing_zeros() }\n"
                          "fn double_width(a: i128): u32 { a.trailing_zeros() }\n"
                          "fn wrap(a: u8, b: u8): u8 { a.wrapping_sub(b) }\n"
                          "fn inferred(): u32 {\n"
                          "    let n = 0;\n"
                          "    let count = n.trailing_zeros();\n"
                          "    let _width: u8 = n;\n"
                          "    count\n"
                          "}\n"
                          "fn main(): i32 {\n"
                          "    if narrow(-128, 1) == 0, narrow(-128, 0) == 7, narrow(-128, -128) == 8,\n"
                          "       middle(-256) == 8, word(0) == 32, word(1024) == 10,\n"
                          "       wide(-1099511627776) == 40, wide(0) == 64, inferred() == 8,\n"
                          "       double_width(1i128 << 100u8) == 100, double_width(0) == 128,\n"
                          "       wrap(0, 1) == 255 { 42 } else { 1 }\n"
                          "}\n")
            output = directory / "integer-methods"
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            llvm_ir = directory / "integer-methods.ll"
            run([native, "build", str(path), "-o", str(llvm_ir), "--emit", "llvm", "--profile", "debug"], env=llvm_env)
            ir = llvm_ir.read_text()
            for width in (8, 16, 32, 64, 128):
                assert len(re.findall(rf"^declare i{width} @llvm\.cttz\.i{width}\(", ir, re.MULTILINE)) == 1, ir
                assert re.search(rf"call i{width} @llvm\.cttz\.i{width}\(i{width} [^,]+, i1 false\)", ir), ir
            assert " = sub i8 " in ir and not re.search(r"\bcall\b[^\n]*\.with\.overflow\.", ir), ir
            path.write_text(
                "const COUNT: u32 = START.wrapping_sub(1u16).trailing_zeros();\n"
                "const ZERO: u32 = 0u16.trailing_zeros();\n"
                "const WRAPPED: u32 = 0u32.wrapping_sub(1u32);\n"
                "const SIGNED: i8 = (-128i8).wrapping_sub(1i8);\n"
                "const MAXIMUM: u128 = 0u128.wrapping_sub(1u128);\n"
                "const START: u16 = 9u16;\n"
                "fn main(): i32 {\n"
                "    if COUNT == 3, ZERO == 16, WRAPPED == 4294967295u32, SIGNED == 127,\n"
                "       !MAXIMUM == 0u128 { 42 } else { 1 }\n"
                "}\n")
            for tool in (executable, native):
                for profile in ("debug", "release"):
                    run([tool, "build", str(path), "-o", str(output), "--profile", profile], env=llvm_env)
                    run([str(output)], 42)
            for declaration in (
                "fn bad(a: u8, b: i8): u8 { a.wrapping_sub(b) }",
                "fn bad(a: i8): i32 { a.trailing_zeros() }",
                "fn bad(a: i8): u32 { a.trailing_zeros(1) }",
                "fn bad(a: bool): u32 { a.trailing_zeros() }",
                "fn bad(): u8 { (0).wrapping_sub(1) }",
            ):
                path.write_text(declaration + "\nfn main(): i32 { 0 }\n")
                for tool in (executable, native):
                    actual = run([tool, "check", str(path)], 1)
                    assert "error[type]" in actual.stderr, actual.stderr
            evidence["cases"].append({"name": "build-native-integer-methods"})
        if selected("build-native-u16"):
            path = source("build-native-u16",
                          "fn compute(value: u16): u16 { (value >> 8u16) + (!value & 255u16) }\n"
                          "fn main(): i32 {\n"
                          "    if compute(0xfed5u16) == 296 && ((-1i16) as u16) as u32 == 65535 { 42 } else { 0 }\n"
                          "}\n")
            output = directory / "u16"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            path.write_text("fn main(): i32 { let _ = 65536u16; 0 }\n")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert "error[type]: integer literal is outside the u16 range" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-u16"})
        if selected("build-native-complement"):
            path = source("build-native-complement",
                          "fn flip(value: i64): i64 { !value }\n"
                          "fn main(): i32 {\n"
                          "    let byte: u8 = !213\n"
                          "    if !false && flip(0) == -1i64 { byte as i32 } else { 0 }\n"
                          "}\n")
            output = directory / "complement"
            for tool in (executable, native):
                run([tool, "build", str(path), "-o", str(output)], env=llvm_env)
                run([str(output)], 42)
            path.write_text("fn main(): i32 { let _ = !(); 0 }\n")
            for tool in (executable, native):
                rejected = run([tool, "check", str(path)], 1)
                assert f"{path}:1:26: error[type]: operation requires a resolved bool or integer type" in rejected.stderr, rejected.stderr
            evidence["cases"].append({"name": "build-native-complement"})
        for name, text, phase in (
            ("check-product-c-record", "@layout(C)\npub copy type Record { kind: u8; ptr_value: ptr<read u8>; len: u64 }\nfn main(): i32 { 0 }", None),
            ("check-product-duplicate-field", "type Record { value: u8; value: bool }\nfn main(): i32 { 0 }", "name"),
            ("check-product-duplicate-layout", "@layout(C)\n@layout(C)\ntype Record { value: u8 }\nfn main(): i32 { 0 }", "attribute"),
            ("check-product-cycle", "type First { second: Second }\ntype Second { first: First }\nfn main(): i32 { 0 }", "type"),
            ("check-product-noncopy-field", "copy type Wrapper { value: Owned }\ntype Owned { value: u64 }\nfn main(): i32 { 0 }", "type"),
            ("check-inline-invalid-argument", "@inline(often)\nfn main(): i32 { 0 }", "attribute"),
            ("check-inline-duplicate", "@inline\n@inline(never)\nfn main(): i32 { 0 }", "attribute"),
            ("check-scalar-forward-call", "fn main(): i32 { (answer() * 2) - 42 }\nfn answer(): i32 { 21 }", None),
            ("check-scalar-return-mismatch", "fn main(): i32 { answer() }\nfn answer(): bool { true }", "type"),
            ("check-scalar-explicit-return-mismatch", "fn main(): i32 { return true }", "type"),
            ("check-scalar-unresolved-call", "fn main(): i32 { missing() }", "name"),
            ("check-scalar-overflow", "fn main(): i32 { 2147483648 }", "type"),
            ("check-scalar-separator", "fn main(): i32 { 1__0 }", "lex"),
            ("check-scalar-u8-context-overflow", "fn small(): u8 { 256 }\nfn main(): i32 { 0 }", "type"),
            ("check-scalar-u32-suffix-overflow", "fn main(): i32 { 4294967296u32 as i32 }", "type"),
            ("check-scalar-usize-suffix-overflow", "fn main(): i32 { 18446744073709551616usize as i32 }", "type"),
            ("check-scalar-cast-literal-default", "fn main(): i32 { (4294967295 as u32) as i32 }", "type"),
            ("check-scalar-unsigned-mixed", "fn main(): i32 { (1u8 + 2u32) as i32 }", "type"),
            ("check-scalar-unsigned-bitwise-mixed", "fn main(): i32 { (1u64 ^ 2usize) as i32 }", "type"),
            ("check-scalar-unsigned-shift-count", "fn main(): i32 { (1u32 << false) as i32 }", "type"),
            ("check-scalar-parameter", "fn main(): i32 { double(21) - 42 }\nfn double(value: i32): i32 { value * 2 }", None),
            ("check-scalar-argument-type", "fn main(): i32 { double(true) }\nfn double(value: i32): i32 { value * 2 }", "type"),
            ("check-scalar-conditional", "fn main(): i32 { if 1 < 2, false != true && true { 0 } else if true { 1 } else { 2 } }", None),
            ("check-scalar-condition-type", "fn main(): i32 { if 1 { 0 } else { 1 } }", "type"),
            ("check-scalar-condition-chain-type", "fn main(): i32 { if false, 1 { 0 } else { 1 } }", "type"),
            ("check-scalar-branch-type", "fn main(): i32 { if true { 1 }; 0 }", "type"),
            ("check-scalar-logical-type", "fn main(): i32 { if true || 1 { 0 } else { 1 } }", "type"),
            ("check-scalar-while-condition", "fn main(): i32 { while 1 {}; 0 }", "type"),
            ("check-scalar-loop-control-outside", "fn main(): i32 { break; 0 }", "type"),
            ("check-scalar-loop-unknown-label", "fn main(): i32 { loop { continue label other } }", "name"),
            ("check-scalar-while-break-value", "fn main(): i32 { while true { break 42 }; 0 }", "type"),
            ("check-scalar-range-mixed", "fn main(): i32 { for _ in 1u8..2u32 {}; 0 }", "type"),
            ("check-scalar-loop-dead-branch-type", "fn main(): i32 { if false { loop { break true } } else { 42 } }", "type"),
            ("check-scalar-test-attribute", '@test\n@ignore("reason")\nfn fixture(): Unit { () }\nfn main(): i32 { 0 }', None),
            ("check-scalar-test-body-error", "@test\nfn fixture(): Unit { missing() }\nfn main(): i32 { 0 }", "name"),
            ("check-scalar-cfg-filter", '@cfg(any(feature = "disabled", false))\nmodule nonexistent\n@cfg(all(true, not(feature = "disabled")))\nfn main(): i32 { 0 }', None),
            ("check-scalar-cfg-invalid", "@cfg(any(true, invalid))\nfn unused(): i32 { 0 }\nfn main(): i32 { 0 }", "attribute"),
        ):
            if not selected(name):
                continue
            path = source(name, text)
            expected = 1 if phase else 0
            reference = run([executable, "check", str(path)], expected)
            actual = run([native, "check", str(path)], expected)
            if phase:
                assert f"error[{phase}]" in reference.stderr and f"error[{phase}]" in actual.stderr, actual.stderr
            else:
                assert not actual.stdout and not actual.stderr, actual.stderr
            evidence["cases"].append({"name": name, "source_sha256": digest(path)})
        if not evidence["cases"]:
            raise ValueError("no parser cases match --filter")

    def inspect_fast_math():
        name = "machine-numeric-explicit-function-and-module-relaxations"
        path = ROOT / "source" / "run" / (name + ".mt")
        profile = "debug"
        output = directory / (name + ".ll")
        run([executable, "build", str(path), "--emit", "llvm",
             "--profile", profile, "-o", str(output)])
        bodies = {}
        for body in re.findall(r"^define [^\n]*\n.*?^}", output.read_text(), re.M | re.S):
            symbol = re.search(r'@(?:"([^"]+)"|([^ (]+))\(', body)
            bodies[symbol[1] or symbol[2]] = body
        flags = {"reassoc", "nnan", "ninf", "nsz", "arcp", "contract", "afn", "fast"}
        for owner, operations, selected in (
                ("multiply_add", {"fmul", "fadd"}, {"contract"}),
                ("<closure-", {"fmul", "fadd"}, {"contract"}),
                ("defaulted.<default.", {"fmul", "fadd"}, {"contract"}),
                ("relaxed.calculate", {"fadd"}, {"reassoc", "arcp", "afn"}),
                ("separate", {"fmul", "fadd"}, set()),
                ("checked", {"fcmp"}, set())):
            matches = [body for symbol, body in bodies.items()
                       if symbol == "mettle." + owner + ".body" or
                       (owner.endswith(("-", ".")) and symbol.startswith("mettle." + owner)
                        and symbol.endswith(".body"))]
            if len(matches) != 1:
                raise AssertionError(f"{owner}: expected one lowered arithmetic body")
            body = matches[0]
            found = set()
            for operation, operands in re.findall(r"\b(fmul|fadd|fcmp)\s+([^\n]+)", body):
                if operation in operations:
                    found.add(operation)
                    actual = set(operands.split()) & flags
                    if actual != selected:
                        raise AssertionError(f"{owner}: expected floating flags {selected}, got {actual}")
            if found != operations:
                raise AssertionError(f"{owner}: missing floating operations {operations - found}")
        evidence["cases"].append({"file": str(path), "source_sha256": digest(path),
                                  "profile": profile, "llvm_sha256": digest(output)})
        path = ROOT / "source" / "run" / "i13-numeric-float-to-int-unchecked.mt"
        output = directory / (path.stem + ".ll")
        run([executable, "build", str(path), "--emit", "llvm",
             "--profile", profile, "-o", str(output)])
        bodies = {}
        for body in re.findall(r"^define [^\n]*\n.*?^}", output.read_text(), re.M | re.S):
            symbol = re.search(r'@(?:"([^"]+)"|([^ (]+))\(', body)
            bodies[symbol[1] or symbol[2]] = body
        expected = {(operation, width) for operation in ("fptosi", "fptoui")
                    for width in (8, 16, 32, 64, 128)}
        for owner, floating in (("every_f32_target", "float"),
                                ("every_f64_target", "double")):
            body = bodies["mettle." + owner + ".body"]
            found = {(operation, int(width)) for operation, width in
                     re.findall(rf"\b(fptosi|fptoui)\s+{floating}\b[^\n]*\bto i(\d+)\b", body)}
            if found != expected or "fptosi.sat" in body or "fptoui.sat" in body:
                raise AssertionError(f"{owner}: missing unchecked conversion or saturating lowering")
        evidence["cases"].append({"file": str(path), "source_sha256": digest(path),
                                  "profile": profile, "llvm_sha256": digest(output)})
    def broken_pipe():
        programs = (
            ("print-to-closed-pipe", "import std.io;", 'io.print(f"line {i}\\n")'),
            ("println-to-closed-pipe", "import std.macros.println;", 'println(f"line {i}")'),
        )
        for name, imports, output in programs:
            program = source(name, f"{imports}\nfn main(): i32 {{\n"
                             "    var i = 0\n"
                             f"    while i < 1000000 {{ {output}; i += 1 }}\n"
                             "    0\n}\n")
            binary = directory / name
            run([executable, "build", str(program), "-o", str(binary)])
            for ignored, expected in ((False, -signal.SIGPIPE), (True, 141)):
                def disposition(ignored=ignored):
                    signal.signal(signal.SIGPIPE, signal.SIG_IGN if ignored else signal.SIG_DFL)
                child = subprocess.Popen([str(binary)], stdout=subprocess.PIPE,
                                         stderr=subprocess.PIPE, preexec_fn=disposition,
                                         env=environment, pass_fds=(lease,))
                child.stdout.read(16)
                child.stdout.close()
                stderr = child.stderr.read()
                status = child.wait()
                evidence["cases"].append({"file": str(program), "sigpipe_ignored": ignored,
                                          "exit_status": status, "stderr": stderr.decode(errors="replace")})
                if status != expected or stderr:
                    raise AssertionError(f"{name}, closed stdout (SIGPIPE ignored={ignored}): expected "
                                         f"{expected} and no output, got {status}: {stderr!r}")

    def sanitizer_probes():
        address = source(
            "asan-heap-overflow",
            "import alloc.boxed\n"
            "fn main(): i32 {\n"
            "    let raw = alloc.boxed.new([42i32; 1]).into_raw()\n"
            "    let value = unsafe { *raw.0.cast<i32>().add(1usize) }\n"
            "    value\n"
            "}\n")
        address_binary = directory / "asan-heap-overflow"
        run([executable, "build", str(address), "-o", str(address_binary),
             "--sanitize", "address"])
        address_env = {"ASAN_OPTIONS": "halt_on_error=1:abort_on_error=0:exitcode=99"}
        report = run([str(address_binary)], expected=99, env=address_env)
        if "AddressSanitizer: heap-buffer-overflow" not in report.stderr:
            raise AssertionError("ASan did not report the emitted heap overflow")
        evidence["cases"].append({
            "file": str(address), "source_sha256": digest(address),
            "sanitizer": "address", "exit_status": report.returncode})

        # Zero-sized values (here the Global allocator) emit no checked access.
        zero_sized = source(
            "asan-zero-sized",
            "import alloc.vec_deque\n"
            "fn main(): i32 {\n"
            "    let queue = vec_deque.new<i32>()\n"
            "    queue.len() as i32\n"
            "}\n")
        zero_sized_binary = directory / "asan-zero-sized"
        run([executable, "build", str(zero_sized), "-o", str(zero_sized_binary),
             "--sanitize", "address"])
        report = run([str(zero_sized_binary)], env=address_env)
        if report.stderr:
            raise AssertionError(f"ASan zero-sized access: {report.stderr!r}")
        evidence["cases"].append({
            "file": str(zero_sized), "source_sha256": digest(zero_sized),
            "sanitizer": "address", "exit_status": report.returncode})

        race = source(
            "tsan-data-race",
            "import std.thread\n"
            "static READY: core.sync.atomic.AtomicUsize = "
            "core.sync.atomic.AtomicUsize.new(0usize)\n"
            "static mut VALUE: i32 = 0\n"
            "fn worker(): i32 {\n"
            "    READY.fetch_add(1usize, core.sync.atomic.Ordering.SeqCst)\n"
            "    while READY.load(core.sync.atomic.Ordering.SeqCst) < 2usize "
            "{ thread.yield_now() }\n"
            "    unsafe { VALUE = 1 }\n"
            "    0\n"
            "}\n"
            "fn main(): i32 {\n"
            "    let first = thread.spawn(take worker)\n"
            "    let second = thread.spawn(take worker)\n"
            "    let a = capture first.join()\n"
            "    let b = capture second.join()\n"
            "    match take a { success(_) => {}, failure(_) => { return 1 } }\n"
            "    match take b { success(_) => {}, failure(_) => { return 2 } }\n"
            "    0\n"
            "}\n")
        race_binary = directory / "tsan-data-race"
        run([executable, "build", str(race), "-o", str(race_binary),
             "--sanitize", "thread"])
        race_env = {"TSAN_OPTIONS": "halt_on_error=1:abort_on_error=0:exitcode=99"}
        report = run([str(race_binary)], expected=99, env=race_env)
        if "ThreadSanitizer: data race" not in report.stderr:
            raise AssertionError("TSan did not report the emitted data race")
        evidence["cases"].append({
            "file": str(race), "source_sha256": digest(race),
            "sanitizer": "thread", "exit_status": report.returncode})

        incompatible = run(
            [executable, "build", str(race), "-o", str(directory / "bad"),
             "--sanitize", "address,thread"], expected=1)
        if "error[feature]" not in incompatible.stderr:
            raise AssertionError("address+thread was not rejected diagnostically")
        unsupported = run(
            [executable, "build", str(race), "-o", str(directory / "bad"),
             "--sanitize", "undefined"], expected=1)
        if "error[feature]" not in unsupported.stderr or \
                "Mettle already checks integer overflow" not in unsupported.stderr:
            raise AssertionError("undefined sanitization was not explained")

    try:
        if mode == "selfhost-lexer":
            selfhost_lexer()
        elif mode == "selfhost-unicode":
            selfhost_unicode()
        elif mode == "selfhost-parser":
            selfhost_parser()
        elif mode == "fast-math":
            inspect_fast_math()
        elif mode == "broken-pipe":
            broken_pipe()
        elif mode == "sanitizers":
            sanitizer_probes()
        elif mode == "syntax":
            await_comparison = source("await-comparison", "async fn f() { a < { await work() } + c }\n")
            projected = run([executable, "syntax", str(await_comparison)]).stdout
            assert "<await-0>" in projected and "<await-1>" not in projected, projected
            for name in ("syntax-composition-values", "syntax-composition-conditions",
                         "syntax-composition-cleanup"):
                formatted = source(name, (ROOT / "source" / "run" / (name + ".mt")).read_text())
                run([executable, "fmt", str(formatted)])
                run([executable, "fmt", str(formatted), "--check"])
                run([executable, "check", str(formatted)])
            text = ("fn get(read input: i32): i32 { input }\n"
                    "fn main(): i32 {\n"
                    "    let value = 9\n"
                    "    if let present(value) = present(value),\n"
                    "       value > 0 { value } else { value }\n"
                    "    value\n"
                    "}\n")
            document = source("condition-binding-navigation", text)
            uri = document.resolve().as_uri()
            lines = text.splitlines()
            requests = [
                {"id": 1, "method": "initialize", "params": {}},
                {"method": "initialized", "params": {}},
                {"method": "textDocument/didOpen", "params": {"textDocument": {
                    "uri": uri, "languageId": "mettle", "version": 1, "text": text}}},
            ]
            positions = [(0, lines[0].rindex("input")),
                         (3, lines[3].rindex("value")),
                         (4, lines[4].index("value")),
                         (4, lines[4].index("value", lines[4].index("{"))),
                         (4, lines[4].rindex("value")),
                         (5, lines[5].index("value"))]
            for identity, (line, character) in enumerate(positions, 2):
                requests.append({"id": identity, "method": "textDocument/definition",
                                 "params": {"textDocument": {"uri": uri},
                                            "position": {"line": line, "character": character}}})
            requests.extend([
                {"id": 8, "method": "textDocument/hover", "params": {
                    "textDocument": {"uri": uri},
                    "position": {"line": 0, "character": lines[0].index("input")}}},
                {"id": 9, "method": "shutdown"},
                {"method": "exit"},
            ])
            wire = ""
            for request in requests:
                body = json.dumps({"jsonrpc": "2.0", **request})
                wire += f"Content-Length: {len(body.encode())}\r\n\r\n{body}"
            response = run([executable, "lsp"], input_text=wire).stdout
            messages = [json.loads(response[match.end():match.end() + int(match[1])])
                        for match in re.finditer(r"Content-Length: (\d+)\r?\n\r?\n", response)]
            replies = {message["id"]: message for message in messages if "id" in message}
            for identity, expected in enumerate(
                    [(0, lines[0].index("input")), (2, lines[2].index("value")),
                     (3, lines[3].index("value")), (3, lines[3].index("value")),
                     (2, lines[2].index("value")), (2, lines[2].index("value"))], 2):
                definitions = replies[identity]["result"]
                if len(definitions) != 1 or definitions[0]["range"]["start"] != {
                        "line": expected[0], "character": expected[1]}:
                    raise AssertionError(f"Conditional binding resolved outside its scope: {identity}: {definitions}")
            if "read input: i32" not in replies[8]["result"]["contents"]["value"]:
                raise AssertionError("Parameter hover lost its prefix access mode")
            pure = source("no-cleanup-trampoline",
                          "fn add(a:i32,b:i32):i32 {a+b}\nfn main(){add(20,22)-42}\n")
            pure_ir = directory / "no-cleanup-trampoline.ll"
            run([executable, "build", str(pure), "--emit", "llvm", "-o", str(pure_ir)])
            if "@mettle_rt_run(" in pure_ir.read_text():
                raise AssertionError("A function without cleanup still uses the unwind trampoline")
            prefix_path = source("try-prefix-precedence",
                                 "fn f():i32 throws i32 {1}\n"
                                 "fn g():i32 throws i32 { try f() + 1 }\nfn main(){0}\n")
            prefix = json.loads(run([executable, "syntax", str(prefix_path)]).stdout)
            body = next(item for item in prefix["functions"] if item["name"] == "g")["body"]
            if body["children"][0]["text"] != "+":
                raise AssertionError("try consumed a lower-precedence binary expression")
            recovery = source("recovery-state",
                              "fn f():i32 {\n" + "let x = -------------------;\n" * 14 +
                              "let valid=1\nreturn valid\n}\nfn main(){0}\n")
            recovered = run([executable, "syntax", str(recovery)], 1)
            if "nesting limit" in recovered.stderr or recovered.stderr.count("error[") != 14:
                raise AssertionError("Parser recovery leaked nesting state")
            cascade = source("no-inference-cascade", "fn f(){1+true}\nfn main(){0}\n")
            result = run([executable, "check", str(cascade)], 1)
            if result.stderr.count("error[") != 1 or "cannot infer recursive" in result.stderr:
                raise AssertionError("An independent type error poisoned later result inference")
            pattern_cascade = source(
                "no-generic-pattern-cascade",
                "enum Slot<K, V> { Empty, Full(K, V) }\n"
                "type M<K, V> { s: Slot<K, V> }\n"
                "extend<K, V> M<K, V> {\n"
                "    fn a(): (read V from self)? {\n"
                "        let s = self.s.missing(1)\n"
                "        match s { Slot.Full(_, v) => present(read v), _ => none }\n"
                "    }\n"
                "}\nfn main(){0}\n")
            result = run([executable, "check", str(pattern_cascade)], 1)
            if result.stderr.count("error[") != 1:
                raise AssertionError("A failed scrutinee cascaded into its generic pattern")
            every = source("every-diagnostic-reported",
                           "".join(f"fn f{i}() {{ 1+true }}\n" for i in range(140)) +
                           "fn main(){0}\n")
            result = run([executable, "check", str(every)], 1)
            if result.stderr.count("error[") != 140:
                raise AssertionError("Diagnostics were discarded")
            visibility = source("one-visibility-diagnostic",
                                "pub parent fn f(){}\nfn main(){0}\n")
            result = run([executable, "check", str(visibility)], 1)
            if result.stderr.count("needs a parent module") != 1:
                raise AssertionError("One visibility restriction was diagnosed repeatedly")
            independent = source(
                "independent-exhaustiveness-budgets",
                "".join(f"fn f{i}(x:i32):i32 {{ match x {{\n" +
                        "".join(f"{j} => {j},\n" for j in range(128)) +
                        "_ => 0\n} }\n" for i in range(200)) + "fn main(){0}\n")
            run([executable, "check", str(independent)])
            unsupported = source("unsupported-target", "fn main(){0}\n")
            for target in ("wasm32-unknown-unknown", "armv7-unknown-linux-gnueabihf"):
                for emission in ("ir", "llvm"):
                    destination = directory / "unsupported.out"
                    destination.write_bytes(b"preserve unsupported output")
                    result = run([executable, "build", str(unsupported), "--target",
                                  target, "--emit", emission, "-o", str(destination)], 1)
                    if "error[feature]" not in result.stderr or destination.read_bytes() != b"preserve unsupported output":
                        raise AssertionError("Unsupported target escaped source admission")
            lexical = ('extern "C" { unsafe fn `type`():Unit; }\n'
                       'fn main() { unsafe { asm!("/* quoted \\"text\\" */") }; 0 }\n')
            lexical_path = source("text-and-quoted-identifiers", lexical)
            for command in ("tokens", "syntax"):
                result = run([executable, command, str(lexical_path)])
                tokens = json.loads(result.stdout)["tokens"]
                if "".join(token["text"] for token in tokens) != lexical:
                    raise AssertionError("Text/backtick tokens lost source bytes")
                for token in tokens:
                    if lexical.encode()[token["begin"]:token["end"]].decode() != token["text"]:
                        raise AssertionError("Text/backtick token has wrong byte span")
                quoted = next(token for token in tokens if token["text"] == "`type`")
                word = next(token for token in tokens if token["text"] == "extern")
                literal = next(token for token in tokens if token["text"] == '"C"')
                if len({quoted["kind"], word["kind"], literal["kind"]}) != 3:
                    raise AssertionError("Quoted identifiers/text were classified as ordinary words")
            literals = ('fn main() { let a = \'x\'; let b = \'\\u{41}\'; let c = b\'a\'; let d = b\'\\x41\';\n'
                        'let e = 1.5e+3; let f = 2f32; let g = 3.25; let h = 42; let i = 0x2a; let `type` = 1;\n'
                        'unsafe { asm!("a\\"b\\\\n\\x41", "") }; 0 }\n')
            literal_path = source("literal-token-kinds", literals)
            for command in ("tokens", "syntax"):
                tokens = json.loads(run([executable, command, str(literal_path)]).stdout)["tokens"]
                if "".join(token["text"] for token in tokens) != literals:
                    raise AssertionError("Literal tokens lost source bytes")
                kinds = {}
                for category, spellings in (
                        ("word", ("fn", "main", "let")), ("symbol", ("{", "=", ";")),
                        ("character", ("'x'", "'\\u{41}'")), ("byte", ("b'a'", "b'\\x41'")),
                        ("floating", ("1.5e+3", "2f32", "3.25")), ("integer", ("42", "0x2a")),
                        ("quoted", ("`type`",)), ("text", ('"a\\"b\\\\n\\x41"', '""'))):
                    found = {token["kind"] for token in tokens if token["text"] in spellings}
                    if len(found) != 1:
                        raise AssertionError(f"{category} tokens have inconsistent kinds {found}")
                    kinds[category] = found.pop()
                if len(set(kinds.values())) != len(kinds):
                    raise AssertionError(f"Distinct literal categories share a token kind: {kinds}")
            text = "// UTF-8 comment: cafÃ©\r\nfn main()\r\n{\r\n /* a\r\n /* b */ c */\r\n(0)\r\n}\r\n"
            path = source("lossless", text)
            for command in ("tokens", "syntax"):
                result = run([executable, command, str(path)])
                tree = json.loads(result.stdout)
                if "".join(token["text"] for token in tree["tokens"]) != text:
                    raise AssertionError("Tokens did not preserve source bytes/trivia")
                for token in tree["tokens"]:
                    if text.encode()[token["begin"]:token["end"]].decode() != token["text"]:
                        raise AssertionError("Token span does not select its original bytes")
            run([executable, "check", str(path)])
            for emit, marker in (("ir", "fn main: i32"), ("llvm", "define i32 @main")):
                output = directory / emit
                run([executable, "build", str(path), "--emit", emit, "-o", str(output)])
                if marker not in output.read_text():
                    raise AssertionError(f"Missing {emit} representation")
            bad = source("recovery", "fn main() {\nlet x =\n;\nlet y =\n;\n0\n}\n")
            result = run([executable, "check", str(bad)], 1)
            if result.stderr.count("error[parse]") < 2:
                raise AssertionError("Parser did not recover to report separate malformed statements")
            bad.write_bytes(b"// invalid UTF-8: \xff\nfn main() { 0 }\n")
            if "error[lex]" not in run([executable, "check", str(bad)], 1).stderr:
                raise AssertionError("Invalid UTF-8 was accepted")
            for text in ("fn main() { " + "!" * 1000 + "true }\n",
                         "fn main() { " + "(" * 1000 + "0" + ")" * 1000 + " }\n"):
                bad.write_text(text)
                if "error[limit]" not in run([executable, "check", str(bad)], 1).stderr:
                    raise AssertionError("Deep syntax did not produce a bounded limit diagnostic")
            bad.write_text("fn main() { 0 }\n")
            run([executable, "build", str(bad), "-o", str(bad)], 1)
            output = directory / "unknown-target.o"
            run([executable, "build", str(bad), "-o", str(output), "--emit", "object",
                 "--target", "unknown-mettle-target"], 1)
            if output.exists():
                raise AssertionError("Unknown target created a published output")
        else:
            raise ValueError(mode)
        if case_filter and not evidence["cases"]:
            raise ValueError("no cases match --filter")
        evidence["status"] = "passed"
    except (Exception, KeyboardInterrupt) as error:
        evidence["status"] = "failed"
        evidence["error"] = str(error)
        raise
    finally:
        evidence["child_peak_rss_high_water"] = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
        evidence["rss_units"] = "bytes" if platform.system() == "Darwin" else "KiB"
        evidence["rss_scope"] = "cumulative child high-water mark, not isolated per-command memory"
        (report / "evidence.json").write_text(json.dumps(evidence, indent=2) + "\n")
    print(f"{mode}: passed; {len(evidence['cases'])} retained cases, {len(evidence['commands'])} commands")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("syntax", "fast-math", "broken-pipe",
                                         "sanitizers", "selfhost-lexer", "selfhost-parser", "selfhost-unicode"))
    parser.add_argument("executable")
    parser.add_argument("directory")
    parser.add_argument("--seed", help="compiled Mettle seed for selfhost probes")
    parser.add_argument("--filter", help="only selfhost lexer/parser cases whose name matches this regular expression")
    parser.add_argument("--ucd-dir", help="pinned Unicode 16.0.0 UCD directory for selfhost-unicode")
    parser.add_argument("--keep-artifacts", action="store_true",
                        help="retain this run's generated files next to its evidence.json")
    args = parser.parse_args()
    if args.mode.startswith("selfhost-") and not args.seed:
        parser.error(args.mode + " requires --seed")
    if args.filter and args.mode not in {"selfhost-parser", "selfhost-lexer"}:
        parser.error("--filter requires selfhost-parser or selfhost-lexer")
    if args.mode == "selfhost-unicode" and not args.ucd_dir:
        parser.error("selfhost-unicode requires --ucd-dir")
    run_suite(args.mode, args.executable, args.directory, args.seed, args.filter, args.ucd_dir,
              args.keep_artifacts)
