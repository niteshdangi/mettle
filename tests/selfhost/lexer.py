import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]

def run_lexer(evidence, executable, seed, directory, run, source, selected, digest):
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
