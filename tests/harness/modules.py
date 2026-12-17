#!/usr/bin/env python3
"""Focused multi-file module compile/run and diagnostic regressions."""

import argparse
import re
import shutil
from pathlib import Path

import processes
import scheduling

TARGET_FILES = {
    "discovered-module-import": {
        "main.ny": "import child;\nfn main() { child.answer() - 42 }\n",
        "child.ny": "pub fn answer() { 42 }\n"},
    "discovered-module-reexport": {
        "main.ny": "import facade;\nfn main() { facade.child.answer() - 42 }\n",
        "facade.ny": "pub import child;\n",
        "facade/child.ny": "pub fn answer() { 42 }\n"},
    "external-inline-alias-group-reexport": {
        "main.ny": "module math;\nimport math.{answer as result};\n"
                   "fn main() { result() - 42 }\n",
        "math.ny": "module detail { pub fn number() { 42 } }\n"
                   "pub import detail.number as answer;\n"},
    "directory-module-inline-child": {
        "main.ny": "module math;\nfn main() { math.answer() - 42 }\n",
        "math/module.ny": "module detail { pub module values; }\n"
                          "pub fn answer() { detail.values.answer() }\n",
        "math/detail/values.ny": "pub fn answer() { 42 }\n"},
}

RAW_PARTS_PROGRAM = 'fn tail<region r>(read v: [u8] from r): read [u8] from r {\n    let p = core.slice.data(v)\n    unsafe { core.slice.from_raw_parts(p.add(1usize), v.len() - 1usize) }\n}\nfn main(): i32 {\n    var a: [u8; 4] = [1u8, 2u8, 3u8, 4u8]\n    let all: read [u8] = read a\n    let t = tail(all)\n    if t.len() != 3usize || t[0] != 2u8 { return 1 }\n    let p = core.ptr.from_mut(a).cast<u8>()\n    let m: mut [u8] = unsafe { core.slice.from_raw_parts_mut(p, 2usize) }\n    m[1] = 9u8\n    if a[1] != 9u8 { return 2 }\n    0\n}\n'
TEXT_SLICE_PROGRAM = """fn main(): i32 {
    let a = "h\\u{e9}llo"
    let b: read core.text.Text = read a[1..3]
    if !(b == "\\u{e9}") { return 1 }
    if a[..1].len() != 1usize || a[3..].len() != 3usize || a[..].len() != 6usize || a[..=0].len() != 1usize { return 2 }
    0
}
"""
TEXT_STATIC_PROGRAM = """static GREETING: read core.text.Text from static = "hi\\u{e9}";
static BYTES: read [u8; 2] from static = b"ab";
fn main(): i32 {
    if GREETING.len() != 4usize { return 1 }
    if BYTES[1] != 98u8 { return 2 }
    let block = \"\"\"
        a\\n"b
        \"\"\"
    if block.len() != 5usize { return 3 }
    0
}
"""
TEXT_PROGRAM = 'import core.iter.Iterator;\nfn code(read text: core.text.Text): usize {\n    var chars = text.chars()\n    var count = 0usize\n    while true {\n        match chars.next() {\n            present(c) => { count += 1usize },\n            none => { break }\n        }\n    }\n    count\n}\nfn valid(read bytes: [u8]): bool {\n    match core.text.from_utf8(bytes) { success(t) => true, failure(_) => false }\n}\nfn two(a: u8, b: u8): bool { let v = [a, b]\n    valid(read v) }\nfn three(a: u8, b: u8, c: u8): bool { let v = [a, b, c]\n    valid(read v) }\nfn four(a: u8, b: u8, c: u8, d: u8): bool { let v = [a, b, c, d]\n    valid(read v) }\nfn main(): i32 {\n    let a = "h\\u{e9}llo\\n"\n    if a.len() != 7usize || code(a) != 6usize { return 1 }\n    if !(a == "h\\u{e9}llo\\n") || a != "h\\u{e9}llo\\n" || a == "hello\\n" { return 2 }\n    if !"".is_empty() || "a\\u{1F600}\\x41\\t\\\\\\"".len() != 9usize { return 3 }\n    if a.as_bytes()[1usize] != 0xc3u8 { return 4 }\n    match a.get(0usize, 2usize) { present(t) => { return 5 }, none => {} }\n    match a.get(0usize, 3usize) { present(t) => { if !(t == "h\\u{e9}") { return 6 } }, none => { return 7 } }\n    if !a.is_char_boundary(3usize) || a.is_char_boundary(2usize) { return 8 }\n    if !a.starts_with("h\\u{e9}l") || a.starts_with("hel") { return 9 }\n    match a.find_byte(0x6cu8) { present(i) => { if i != 3usize { return 10 } }, none => { return 11 } }\n    if two(0xc0u8, 0x80u8) || !two(0xc2u8, 0xa9u8) || two(0xe2u8, 0x82u8) { return 12 }\n    if two(0x80u8, 0x41u8) || two(0xffu8, 0x41u8) { return 13 }\n    if three(0xe0u8, 0x80u8, 0x80u8) || three(0xedu8, 0xa0u8, 0x80u8) { return 14 }\n    if !three(0xe2u8, 0x82u8, 0xacu8) || three(0xe2u8, 0x82u8, 0x41u8) { return 15 }\n    if four(0xf4u8, 0x90u8, 0x80u8, 0x80u8) || four(0xf0u8, 0x80u8, 0x80u8, 0x80u8) { return 16 }\n    if !four(0xf0u8, 0x9fu8, 0x98u8, 0x80u8) { return 17 }\n    0\n}\n'


def run(arguments, expected=0):
    if arguments[1:2] in (["build"], ["check"]):
        arguments = [*arguments, "--standalone"]
    result = processes.run(arguments, text=True, capture_output=True)
    if result.returncode != expected:
        raise AssertionError(
            f"{arguments!r}: expected {expected}, got {result.returncode}\n"
            f"{result.stdout}{result.stderr}")
    return result


def main(executable, directory, only=None, *, jobs=4, pattern=None,
         shard_index=0, shard_count=1):
    if jobs < 1:
        raise ValueError("jobs must be positive")
    if pattern is not None and only != "library":
        raise ValueError("--filter selects core library source stems; use library mode")
    executable = str(Path(executable).resolve())
    directory = Path(directory).resolve()
    if shard_count > 1:
        directory /= f"shard-{shard_index}"
    directory.mkdir(parents=True, exist_ok=True)

    def case(name, files, phase=None, message=None, location=None, diagnostic_file="main.ny", options=(), expected_exit=0, expected_stderr=None, count=None, build_only=False):
        root = directory / name
        shutil.rmtree(root, ignore_errors=True)
        root.mkdir(parents=True)
        for path, text in files.items():
            target = root / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(text)
        source = root / "main.ny"
        program = root / "program"
        if message:
            program.write_bytes(b"preserve prior output")
            result = run([executable, "build", str(source), "-o", str(program), *options], 1)
            line, column = location
            intended = (re.escape(f"{root / diagnostic_file}:{line}:{column}: error[{phase}]:") +
                        r"[^\n]*" + re.escape(message))
            if not re.search(intended, result.stderr):
                raise AssertionError(f"{name}: wrong diagnostic:\n{result.stderr}")
            if count is not None and result.stderr.count("error[") != count:
                raise AssertionError(f"{name}: expected {count} diagnostics:\n{result.stderr}")
            if program.read_bytes() != b"preserve prior output":
                raise AssertionError(f"{name}: failed build damaged prior output")
        else:
            run([executable, "build", str(source), "-o", str(program), *options])
            if not build_only:
                executed = processes.run([str(program)], text=True, capture_output=True)
                if executed.returncode != expected_exit:
                    raise AssertionError(f"{name}: expected exit {expected_exit}, got "
                                         f"{executed.returncode}\n{executed.stdout}{executed.stderr}")
                if expected_stderr and expected_stderr not in executed.stderr:
                    raise AssertionError(f"{name}: missing panic {expected_stderr!r}: "
                                         f"{executed.stderr!r}")
        return root

    def library_cases():
        # Native `core` library behavior: each program returns 0 when every check holds.
        selected = re.compile(pattern) if pattern is not None else None
        programs = [program for program in sorted((Path(__file__).parents[1] / "library" / "core").glob("*.ny"))
                    if selected is None or selected.search(program.stem)]
        if not programs:
            raise ValueError("no core cases selected")
        programs = scheduling.select(programs, lambda program: program.stem,
                                     shard_index, shard_count)
        results = scheduling.run(
            programs, lambda program: case("library-core-" + program.stem.replace("_", "-"),
                                           {"main.ny": program.read_text()}),
            directory, jobs, lambda program: program.stem)
        failures = [f"{program.stem}: {error}" for program, _, error, _ in results if error]
        if failures:
            raise AssertionError("\n".join(failures))
        if pattern is not None or shard_index != 0:
            return
        case("library-builtin-pointer-does-not-load-core", {
            "lib/core/module.ny": "pub module ptr;\n"
                                 "pub fn broken(): i32 { missing() }\n",
            "main.ny": "fn main(): i32 {\n"
                       "    let pointer = core.ptr.null_mut<i32>()\n"
                       "    0\n"
                       "}\n"},
             options=["--library-dir", str(
                 directory / "library-builtin-pointer-does-not-load-core" / "lib")])
        absent = case("library-core-unwrap-none-aborts", {
            "main.ny": "import core.option;\nfn nothing(): i32? { none }\n"
                       "fn main(): i32 { nothing().or_panic() }\n"}, build_only=True)
        aborted = processes.run([str(absent / "program")], capture_output=True)
        if aborted.returncode != 101 or b"called `or_panic` on an absent value" not in aborted.stderr:
            raise AssertionError(f"or_panic panic: {aborted.returncode} {aborted.stderr!r}")
        case("library-prelude-names-need-no-import", {
            "main.ny": "fn order(a: i32, b: i32): Ordering { a.cmp(b) }\n"
                       "fn size(read t: Text): usize { t.len() }\n"
                       "module inner { pub fn text_len(read t: Text): usize { t.len() } }\n"
                       "fn main(): i32 {\n"
                       "    assert(size(\"abc\") == 3usize && inner.text_len(\"hi\") == 2usize, \"lengths\")\n"
                       "    match order(1, 2) { Ordering.Less => 0, _ => 1 }\n}\n"})
        case("library-prelude-is-shadowed-by-declarations-and-imports", {
            "main.ny": "type Ordering { rank: i32 }\n"
                       "import core.text.Text as Words;\n"
                       "fn assert(flag: bool, rank: i32): i32 { if flag { rank } else { 1 } }\n"
                       "fn size(read t: Words): usize { t.len() }\n"
                       "fn main(): i32 { let order = Ordering(assert(true, 0)); order.rank + (size(\"\") as i32) }\n"})
        case("library-prelude-absent-when-core-is-user-defined", {
            "main.ny": "module core { pub fn answer(): i32 { 42 } }\n"
                       "fn size(read t: Text): i32 { 0 }\nfn main(): i32 { core.answer() - 42 }\n"},
             "name", "unresolved or inaccessible type 'Text'", (2, 14))
        panicked = case("library-panic-reports-message-and-exits-101", {
            "main.ny": "fn nothing(): i32? { none }\n"
                       "fn main(): i32 { let guard = nothing()\n guard.or_panic(\"value was required\") }\n"},
             build_only=True)
        exited = processes.run([str(panicked / "program")], capture_output=True, text=True)
        if exited.returncode != 101 or "panicked: value was required" not in exited.stderr:
            raise AssertionError(f"panic status/message: {exited.returncode} {exited.stderr!r}")
        explicit = case("library-panic-function-unwinds-and-exits-101", {
            "main.ny": "fn check(ok: bool) { if !ok { panic(\"check failed\") } }\n"
                       "fn main(): i32 { check(false)\n 0 }\n"}, build_only=True)
        exited = processes.run([str(explicit / "program")], capture_output=True, text=True)
        if exited.returncode != 101 or "panicked: check failed" not in exited.stderr:
            raise AssertionError(f"panic status/message: {exited.returncode} {exited.stderr!r}")
        freestanding = case("library-panic-freestanding-traps", {
            "main.ny": "fn main(): i32 { panic(\"no sink\") }\n"},
             options=["--freestanding", "--emit", "llvm"], build_only=True)
        listing = (freestanding / "program").read_text()
        if "llvm.trap" not in listing or "nylon_rt_panic_message" in listing:
            raise AssertionError("freestanding panic must lower to a trap without the hosted hook")

    if only == "library":
        library_cases()
        print("Native core library programs passed")
        return
    for name, files in TARGET_FILES.items():
        case(name, files)
    case("external-file-nested-child", {
        "main.ny": "module math;\nfn main() { math.answer() - 42 }\n",
        "math.ny": "module values;\n"
                   "pub fn answer() { values.answer() }\n",
        "math/values.ny": "pub fn answer() { 42 }\n"})
    case("private-parent-visible-to-descendant", {
        "main.ny": "fn answer() { 42 }\n"
                   "module child { pub fn result() { super.answer() } }\n"
                   "fn main() { child.result() - 42 }\n"})
    case("restricted-visible-siblings", {
        "main.ny": "module outer {\n"
                   "module a { pub parent fn answer() { 42 } }\n"
                   "module b { pub fn answer() { super.a.answer() } }\n"
                   "pub fn result() { b.answer() }\n}\n"
                   "fn main() { outer.result() - 42 }\n"})
    case("same-declaration-two-globs", {
        "main.ny": "module base { pub fn answer() { 42 } }\n"
                   "module a { pub import main.base.answer; }\n"
                   "module b { pub import main.base.answer; }\n"
                   "import a.*;\nimport b.*;\nfn main() { answer() - 42 }\n"})
    case("explicit-before-globs-independent-of-order", {
        "main.ny": "module a { pub fn answer() { 1 } }\n"
                   "module b { pub fn answer() { 42 } }\n"
                   "import a.*;\nimport b.answer;\n"
                   "fn main() { answer() - 42 }\n"})
    case("nominal-alias-static-and-method", {
        "main.ny": "module geometry {\n"
                   "pub copy type Point { pub x: i32; pub y: i32;\n"
                   "pub static fn make(x: i32, y: i32): Self { Self(x, y) }\n"
                   "pub fn sum() { self.x + self.y }\n}\n"
                   "pub alias Position = Point;\n}\n"
                   "import geometry.Position as P;\n"
                   "fn inspect(read value: P) { value.sum() }\n"
                   "fn main() { let value = P.make(20, 22); inspect(value) - 42 }\n"})
    case("distinct-nominal-module-identities", {
        "main.ny": "module a { pub copy type Record { pub x: i32 }\n"
                   "pub fn make(): Record { Record(20) } }\n"
                   "module b { pub copy type Record { pub x: i32 }\n"
                   "pub fn make(): Record { Record(22) } }\n"
                   "fn main() { a.make().x + b.make().x - 42 }\n"})
    case("imported-enum-variants", {
        "main.ny": "module colors { pub enum Color { Red(i32), Blue } }\n"
                   "import colors.Color.{Red as R, Blue as B};\n"
                   "fn main() { let red = R(42); let blue = B;\n"
                   "let answer = match red {\n"
                   "colors.Color.Red(value) => value,\n"
                   "colors.Color.Blue => 1 };\n"
                   "match blue { colors.Color.Red(_) => 1,\n"
                   "colors.Color.Blue => answer - 42 } }\n"})
    case("distinct-type-and-value-namespaces", {
        "main.ny": "module model { pub enum Tag { Value }\n"
                   "pub fn Tag() { 42 } }\n"
                   "fn main() { let tag: model.Tag = model.Tag.Value;\n"
                   "model.Tag() - 42 }\n"})
    case("local-binding-and-method-precede-imported-variant", {
        "main.ny": "enum Token { UnitValue }\n"
                   "import Token.UnitValue as get;\n"
                   "copy type Value { fn get() { 42 } }\n"
                   "fn main() { let get = 0; let value = Value();\n"
                   "if value.get() == 42 && get == 0 { 0 } else { 1 } }\n"})
    case("public-custom-constructor-private-fields", {
        "main.ny": "module hidden { pub type Value { value: i32;\n"
                   "pub init(value: i32) { self.value = value }\n"
                   "pub fn get() { self.value } } }\n"
                   "fn main() { hidden.Value(42).get() - 42 }\n"})
    case("defaults-use-declaration-module-and-unique-symbols", {
        "main.ny": "module a { fn value() { 20 }\n"
                   "pub fn answer(input: i32 = value()) { input } }\n"
                   "module b { fn value() { 22 }\n"
                   "pub fn answer(input: i32 = value()) { input } }\n"
                   "fn main() { a.answer() + b.answer() - 42 }\n"})
    case("private-item", {
        "main.ny": "module child { fn hidden() { 42 } }\n"
                   "fn main() { child.hidden() }\n"},
         "name", "unresolved or inaccessible function 'child.hidden'", (2, 13))
    case("alias-destructor-call", {
        "main.ny": "type Guard { drop {} }\nalias Alias = Guard;\n"
                   "fn main() { var guard = Guard(); Alias.drop(guard); 0 }\n"},
         "ownership", "cannot invoke a destructor directly", (3, 34))
    case("module-qualified-destructor-call", {
        "main.ny": "module resource { pub type Guard { drop {} } }\n"
                   "fn main() { var guard = resource.Guard();\n"
                   "resource.Guard.drop(guard); 0 }\n"},
         "ownership", "cannot invoke a destructor directly", (3, 1))
    case("module-receiver-destructor-call", {
        "main.ny": "module resource { pub type Guard { drop {} } }\n"
                   "fn main() { var guard = resource.Guard(); guard.drop(); 0 }\n"},
         "ownership", "cannot invoke a destructor directly", (2, 43))
    case("enum-is-not-a-product-constructor", {
        "main.ny": "enum Choice { First(i32), Second }\n"
                   "fn main() { let forged = Choice(0, 42); 0 }\n"},
         "type", "enum construction requires a named variant", (2, 26))
    case("private-field-read", {
        "main.ny": "module hidden { pub type Value { value: i32 }\n"
                   "pub fn make(): Value { Value(42) } }\n"
                   "fn main() { hidden.make().value }\n"},
         "name", "private or restricted field 'value' is inaccessible", (3, 13))
    case("private-field-constructor", {
        "main.ny": "module hidden { pub type Value { value: i32 } }\n"
                   "fn main() { let value = hidden.Value(42); 0 }\n"},
         "name", "private or restricted field 'value' is inaccessible", (2, 25))
    case("private-method", {
        "main.ny": "module hidden { pub type Value { pub value: i32;\n"
                   "fn get() { self.value } }\n"
                   "pub fn make(): Value { Value(42) } }\n"
                   "fn main() { hidden.make().get() }\n"},
         "name", "private or restricted function 'Value.get' is inaccessible", (4, 13))
    case("private-reexport", {
        "main.ny": "module child { fn hidden() { 42 }\n"
                   "pub import hidden as exposed; }\n"
                   "fn main() { 0 }\n"},
         "name", "cannot reexport private or restricted item 'exposed'", (2, 5))
    case("package-private-reexport", {
        "main.ny": "fn hidden() { 42 }\n"
                   "pub import hidden as exposed;\n"
                   "fn main() { 0 }\n"},
         "name", "cannot reexport private or restricted item 'exposed'", (2, 5))
    case("restriction-path-removed", {
        "main.ny": "module a {}\nmodule b { pub(main.a) fn bad() { 0 } }\n"
                   "fn main() { 0 }\n"},
         "parse", "'pub(path)' visibility was removed; use 'internal' for package visibility or 'pub parent' for the parent module", (2, 15))
    case("restricted-denied", {
        "main.ny": "module outer { pub parent module child {\n"
                   "pub parent fn hidden() { 42 } } }\n"
                   "fn main() { outer.child.hidden() }\n"},
         "name", "unresolved or inaccessible function 'outer.child.hidden'", (3, 13))
    case("ambiguous-globs", {
        "main.ny": "module a { pub fn value() { 1 } }\n"
                   "module b { pub fn value() { 2 } }\n"
                   "import a.*;\nimport b.*;\nfn main() { value() }\n"},
         "name", "ambiguous import for 'value'", (5, 13))
    case("duplicate-explicit-imports", {
        "main.ny": "module a { pub fn value() { 1 } }\n"
                   "import a.value;\nimport a.value;\nfn main() { 0 }\n"},
         "name", "duplicate explicit binding 'value'", (3, 1))
    case("cyclic-imports", {
        "main.ny": "import second as first;\nimport first as second;\n"
                   "fn main() { 0 }\n"},
         "name", "unresolved, inaccessible, ambiguous or cyclic import 'second'", (1, 1))
    case("missing-external", {
        "main.ny": "module missing;\nfn main() { 0 }\n"},
         "name", "external module 'missing' requires exactly one of", (1, 1))
    case("two-external-candidates", {
        "main.ny": "module child;\nfn main() { 0 }\n",
        "child.ny": "fn unused() { 1 }\n",
        "child/module.ny": "fn unused() { 2 }\n"},
         "name", "external module 'child' matches both", (1, 1))
    case("imported-directory-module", {
        "main.ny": "import child.value;\nfn main(): i32 { value() - 42 }\n",
        "child/module.ny": "pub fn value(): i32 { 42 }\n"})
    case("imported-directory-main-not-discovered", {
        "main.ny": "import child.value;\nfn main(): i32 { value() - 42 }\n",
        "child/main.ny": "pub fn value(): i32 { 42 }\n"},
         "name", "unresolved, inaccessible, ambiguous or cyclic import 'child::value'", (1, 1))
    case("external-file-diagnostic", {
        "main.ny": "module child;\nfn main() { 0 }\n",
        "child.ny": "fn broken() { missing() }\n"},
         "name", "unresolved or inaccessible function 'missing'", (1, 15), "child.ny")
    # Native library mounting and text literals.
    case("library-text-literals", {"main.ny": TEXT_PROGRAM})
    case("library-text-invalid-escape", {
        "main.ny": "fn main(): i32 { let t: read core.text.Text from static = \"a\\q\"\n 0 }\n"},
         "lex", "invalid text escape", (1, 59), count=1)
    case("library-text-invalid-escape-no-cascade", {
        "main.ny": "fn main(): i32 { let n = \"a\\q\".len()\n 0 }\n"},
         "lex", "invalid text escape", (1, 26), count=1)
    case("library-text-range-slicing", {"main.ny": TEXT_SLICE_PROGRAM})
    case("library-text-range-slicing-non-boundary-traps", {
        "main.ny": "fn main(): i32 { let a = \"h\\u{e9}llo\"\n let b = read a[1..2]\n if b.len() == 9usize { return 1 }\n 0 }\n"},
         expected_exit=101, expected_stderr="text slice is out of bounds or not on a character boundary")
    case("library-text-range-slicing-out-of-bounds-traps", {
        "main.ny": "fn main(): i32 { let a = \"hello\"\n let b = read a[2..9]\n if b.len() == 9usize { return 1 }\n 0 }\n"},
         expected_exit=101, expected_stderr="text slice is out of bounds or not on a character boundary")
    case("library-text-static-and-raw-literals", {"main.ny": TEXT_STATIC_PROGRAM})
    case("library-slice-from-raw-parts", {"main.ny": RAW_PARTS_PROGRAM})
    case("library-subslice-keeps-source-region", {
        "main.ny": "fn pick<region a, region b>(read v: [u8] from a, read w: [u8] from b): read [u8] from a {\n    read w[0..1]\n}\nfn main(): i32 { 0 }\n"},
         "region", "view region or invariant payload does not satisfy its declared relationship", (1, 89))
    library = {"lib/core/module.ny": "pub module text;\npub fn answer(): i32 { 42 }\n",
               "lib/core/text.ny": "pub type Text { bytes: [u8] }\n",
               "lib/alloc/module.ny": "pub fn broken(): i32 { missing() }\n",
               "lib/std/module.ny": "pub fn broken(): i32 { missing() }\n"}
    custom = ["--library-dir", str(directory / "library-custom-dir-item" / "lib")]
    case("library-custom-dir-item", {
        **library, "main.ny": "fn main(): i32 { core.answer() - 42 }\n"}, options=custom)
    case("library-alloc-reaches-core-by-package-path", {
        "lib/core/module.ny": "pub fn answer(): i32 { 42 }\n",
        "lib/alloc/module.ny": "pub fn via_core(): i32 { core.answer() }\n",
        "lib/std/module.ny": "",
        "main.ny": "fn main(): i32 { alloc.via_core() - 42 }\n"},
         options=["--library-dir", str(directory / "library-alloc-reaches-core-by-package-path" / "lib")])
    case("library-diagnostic-in-library-file", {
        **library, "main.ny": "fn main(): i32 { std.broken() }\n"},
         "name", "unresolved or inaccessible function 'missing'", (1, 24),
         "lib/std/module.ny", ["--library-dir", str(directory / "library-diagnostic-in-library-file" / "lib")])
    case("library-user-root-shadows", {
        "main.ny": "module core { pub fn answer(): i32 { 42 } }\n"
                   "fn main(): i32 { core.answer() - 42 }\n"})
    layering = {"lib/core/module.ny": "pub fn up(): i32 { alloc.broken() }\n",
                "lib/alloc/module.ny": "pub fn broken(): i32 { 0 }\n",
                "lib/std/module.ny": "pub fn broken(): i32 { 0 }\n"}
    case("library-core-depends-on-alloc", {
        **layering, "main.ny": "fn main(): i32 { core.up() }\n"},
         "name", "library module 'core' may not depend on 'alloc'", (1, 20),
         "lib/core/module.ny", ["--library-dir", str(directory / "library-core-depends-on-alloc" / "lib")])
    case("library-std-freestanding", {
        "main.ny": "fn main(): i32 { std.answer() }\n"},
         "name", "library module 'std' is not available in a freestanding build", (1, 18),
         options=["--freestanding", "--emit", "object"])
    case("library-missing-file", {
        "lib/other/module.ny": "", "main.ny": "fn main(): i32 { alloc.x() }\n"},
         "name", "library module 'alloc'", (1, 18),
         options=["--library-dir", str(directory / "library-missing-file" / "lib")])
    root = directory / "library-freestanding-object"
    shutil.rmtree(root, ignore_errors=True)
    root.mkdir(parents=True)
    (root / "main.ny").write_text(
        'fn size(): usize { let t = "h\\u{e9}llo"\n t.len() }\n')
    run([executable, "build", str(root / "main.ny"), "--freestanding",
         "--emit", "object", "-o", str(root / "main.o")])
    root = case("canonical-file-identity", {
        "main.ny": "module first;\nfn main() { 0 }\n",
        "first.ny": "fn unused() { 0 }\n"})
    (root / "second.ny").unlink(missing_ok=True)
    (root / "second.ny").symlink_to("first.ny")
    (root / "main.ny").write_text("module first;\nmodule second;\nfn main() { 0 }\n")
    result = run([executable, "check", str(root / "main.ny")], 1)
    if f"{root / 'main.ny'}:2:1: error[name]:" not in result.stderr or \
            "more than one module identity" not in result.stderr:
        raise AssertionError(f"duplicate canonical source accepted:\n{result.stderr}")
    print("Module multi-file compile/run and diagnostic cases passed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable")
    parser.add_argument("directory")
    parser.add_argument("only", nargs="?", choices=("library",))
    scheduling.arguments(parser, 4)
    parser.add_argument("--filter", help="select only matching core library source stems")
    args = parser.parse_args()
    main(args.executable, args.directory, args.only, jobs=args.jobs, pattern=args.filter,
         shard_index=args.shard_index, shard_count=args.shard_count)
