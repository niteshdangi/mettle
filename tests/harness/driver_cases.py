import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path
import package_support as support
import processes
from package_support import (build_and_run, edit, exit_code, explained, invoke,
                             invoke_json, lock_of, packages)


TEST_SOURCE = (
    "fn main(): i32 { 99 }\n"
    "fn add(a: i32, b: i32): i32 { a + b }\n"
    "@test\n"
    "fn passes() { if add(1, 2) != 3 { panic(\"bad add\") } }\n"
    "@test\n"
    "fn panics() { panic(\"boom\") }\n"
    "@test\n"
    "@ignore(\"slow\")\n"
    "fn skipped() { panic(\"must not run\") }\n"
    "@test\n"
    "@should_panic(\"expected boom\")\n"
    "fn expects_panic() { panic(\"expected boom\") }\n"
    "@test\n"
    "fn returns_failure(): Unit throws i32 { throw 5 }\n")


DOC_SOURCE = (
    "//! Arithmetic helpers.\n"
    "//!\n"
    "//! Use `add` to sum.\n"
    "\n"
    "/// Adds two numbers.\n"
    "///\n"
    "/// ```\n"
    "/// ~ let unused = 0\n"
    "/// if add(1, 2) != 3 { panic(\"bad add\") }\n"
    "/// ```\n"
    "pub fn add(a: i32, b: i32): i32 { a + b }\n"
    "\n"
    "/// Doubles a number.\n"
    "///\n"
    "/// ```\n"
    "/// if twice(2) != 5 { panic(\"doc boom\") }\n"
    "/// ```\n"
    "///\n"
    "/// ```compile_fail(type)\n"
    "/// let x: i32 = true\n"
    "/// ```\n"
    "///\n"
    "/// ```should_panic\n"
    "/// panic(\"expected\")\n"
    "/// ```\n"
    "///\n"
    "/// ```no_run\n"
    "/// loop {}\n"
    "/// ```\n"
    "///\n"
    "/// ```text\n"
    "/// not code\n"
    "/// ```\n"
    "pub fn twice(a: i32): i32 { add(a, a) }\n"
    "fn private_helper(): i32 { 1 }\n")


def check_report_gaps_continues_through_borrow_failures():
    source = support.evidence / "report-gaps.ny"
    invalid = (
        "copy type R<region r> { value: read i32 from r }\n"
        "fn first(mut target: R) { let owned = 42; target.value = read owned }\n"
        "fn second(mut target: R) { let owned = 43; target.value = read owned }\n"
        "fn main() { 0 }\n")
    source.write_text(invalid)
    ordinary = invoke(["check", source], 1, "error[ownership]")
    assert ordinary.count("error[ownership]") == 1, ordinary
    assert "report-gaps.ny:2:" in ordinary and "report-gaps.ny:3:" not in ordinary, ordinary
    assert "nylon: note:" not in ordinary, ordinary
    reported = invoke(["check", source, "--report-gaps"], 1, "error[ownership]")
    assert reported.count("error[ownership]") == 2, reported
    assert "report-gaps.ny:2:" in reported and "report-gaps.ny:3:" in reported, reported
    assert reported.count("caller-owned storage") == 2, reported
    assert "several errors were reported" not in reported and "nylon: note:" not in reported, reported
    source.write_text("fn main(): i32 { 0 }\n")
    assert not invoke(["check", source, "--report-gaps"])
    invoke(["check", source, "--report-gaps", "--report-gaps"], 2, "--report-gaps")
    package = support.evidence / "report-gaps-package"
    (package / "src").mkdir(parents=True)
    (package / "nylon.pkg").write_text('name: "report-gaps"\nversion: "0.1.0"\n')
    (package / "src/main.ny").write_text(invalid)
    package_report = invoke(["check", package, "--report-gaps"], 1, "error[ownership]")
    assert package_report.count("error[ownership]") == 2, package_report
    assert "main.ny:2:" in package_report and "main.ny:3:" in package_report, package_report


def fmt_normalizes_layout_only():
    # Indentation, spacing, trailing whitespace and blank runs change; the
    # comments, the multi-line text block and the line structure do not.
    messy = (
        "// header comment   \n"
        "fn   double(value:i32):i32=>value  *  2\n"
        "interface   Twice {\n"
        "fn value():i32;\n"
        "fn twice():i32=>self.value()  *  2\n"
        "}\n"
        "type Number {\n"
        "fn twice():i32=>self.value  *  2\n"
        "}\n"
        "fn   add(a:i32,b: i32) : i32 {\n"
        "        a   +   b\n"
        "}\n"
        "\n\n\n\n"
        "/* block\n"
        "     comment */\n"
        "fn main(): i32 {\n"
        "  let text = \"\"\"\n"
        "   raw one\n"
        "   raw two  \n"
        "   \"\"\"\n"
        "\tlet total = add( 1,2 )    // note  \n"
        "  let list = [1,\n"
        "  2,\n"
        "      3]\n"
        "    if total == 3 && list.len() == 3usize {\n"
        "   return  0\n"
        "      }\n"
        "  let sum = add(\n"
        "add(1, 2),\n"
        "         3\n"
        "    )\n"
        "    total  +  sum\n"
        "}   \n\n\n")
    expected = (
        "// header comment\n"
        "fn double(value: i32): i32 => value * 2\n"
        "interface Twice {\n"
        "    fn value(): i32;\n"
        "    fn twice(): i32 => self.value() * 2\n"
        "}\n"
        "type Number {\n"
        "    fn twice(): i32 => self.value * 2\n"
        "}\n"
        "fn add(a: i32, b: i32): i32 {\n"
        "    a + b\n"
        "}\n"
        "\n"
        "/* block\n"
        "     comment */\n"
        "fn main(): i32 {\n"
        "    let text = \"\"\"\n"
        "   raw one\n"
        "   raw two  \n"
        "   \"\"\"\n"
        "    let total = add(1, 2) // note\n"
        "    let list = [1,\n"
        "        2,\n"
        "        3]\n"
        "    if total == 3 && list.len() == 3usize {\n"
        "        return 0\n"
        "    }\n"
        "    let sum = add(\n"
        "        add(1, 2),\n"
        "        3\n"
        "    )\n"
        "    total + sum\n"
        "}\n")
    source = support.evidence / "messy.ny"
    source.write_text(messy)
    invoke(["fmt", source, "--check"], 1,
           ["messy.ny", "would be reformatted", "line 1)"])
    assert source.read_text() == messy
    invoke(["fmt", source])
    assert source.read_text() == expected, source.read_text()
    text = invoke(["fmt", source])
    assert "formatted" not in text, text
    invoke(["fmt", source, "--check"])
    assert source.read_text() == expected
    broken = support.evidence / "broken.ny"
    broken.write_text("fn main(): i32 {  0\n")
    invoke(["fmt", broken], 1)
    assert broken.read_text() == "fn main(): i32 {  0\n"
    # Files that define declarative macros are checked after expansion.
    macro = support.evidence / "macro.ny"
    macro.write_text("macro square {\n    ($x:expr)  =>  { $x*$x };\n}\n"
                     "fn main(): i32 {\n  square!(3)  -  9\n}\n"
                     "fn compare(a: i32, b: i32): bool {\n"
                     "a>\nb\n}\n")
    invoke(["fmt", macro])
    assert macro.read_text() == ("macro square {\n    ($x:expr) => { $x*$x };\n}\n"
                                 "fn main(): i32 {\n    square!(3) - 9\n}\n"
                                 "fn compare(a: i32, b: i32): bool {\n"
                                 "    a>\n        b\n}\n"), \
        macro.read_text()
    wide_left = "left_" + "x" * 60
    wide_right = "right_" + "y" * 60
    before = (
        f"fn generic<{wide_left}, {wide_right}>() {{}}\n"
        f"fn parameters({wide_left}: i32, {wide_right}: i32) {{}}\n"
        "fn call_wrap() {\n"
        f"    call({wide_left}, {wide_right})\n"
        "}\n"
        "fn chain_wrap() {\n"
        f"    {wide_left}.first().long_method_name_that_is_long_enough()\n"
        "}\n"
        "fn binary_wrap() {\n"
        f"    let sum = {wide_left} + {wide_right} + 1\n"
        "}\n"
        "fn collection_wrap() {\n"
        f"    let values = [{wide_left}, {wide_right}]\n"
        "}\n"
        "fn record_wrap() {\n"
        f"    let value = Record({wide_left}, {wide_right})\n"
        "}\n"
        "fn match_wrap(input: i32) {\n"
        f"    match input {{ {wide_left} => 1, {wide_right} => 2 }}\n"
        "}\n")
    expected_after = (
        f"fn generic<{wide_left},\n"
        f"    {wide_right}>() {{}}\n"
        f"fn parameters({wide_left}: i32,\n"
        f"    {wide_right}: i32) {{}}\n"
        "fn call_wrap() {\n"
        f"    call({wide_left},\n"
        f"        {wide_right})\n"
        "}\n"
        "fn chain_wrap() {\n"
        f"    {wide_left}.first().long_method_name_that_is_long_enough()\n"
        "}\n"
        "fn binary_wrap() {\n"
        f"    let sum = {wide_left} +\n"
        f"        {wide_right} + 1\n"
        "}\n"
        "fn collection_wrap() {\n"
        f"    let values = [{wide_left},\n"
        f"        {wide_right}]\n"
        "}\n"
        "fn record_wrap() {\n"
        f"    let value = Record({wide_left},\n"
        f"        {wide_right})\n"
        "}\n"
        "fn match_wrap(input: i32) {\n"
        f"    match input {{ {wide_left} => 1,\n"
        f"        {wide_right} => 2 }}\n"
        "}\n")
    long = support.evidence / "long-layout.ny"
    long.write_text(before)
    expected = support.evidence / "long-layout.expected.ny"
    expected.write_text(expected_after)
    invoke(["fmt", long])
    formatted = long.read_text()
    assert formatted == expected.read_text(), formatted
    assert all(len(line) <= 100 for line in formatted.splitlines()
               if "long_method_name" not in line), formatted
    invoke(["fmt", long, "--check"])
    assert long.read_text() == formatted
    edges = support.evidence / "formatter-edges.ny"
    edges.write_text(
        "fn compare(left: i32, right: i32): bool {\n"
        "    left>\n"
        "right\n"
        "}\n"
        "type Item {\n"
        "    value: Heap<core.sync.atomic.AtomicUsize>\n"
        "    enabled: bool\n"
        "}\n"
        "fn selected(): i32 {\n"
        "    let result = match 1 {\n"
        "0 => { 0 },\n"
        "1 => { 1 },\n"
        "}\n"
        "    result\n"
        "}\n"
        "fn returned(): i32 {\n"
        "    return match 1 {\n"
        "0 => 0,\n"
        "1 => 1,\n"
        "}\n"
        "}\n")
    invoke(["fmt", edges])
    assert edges.read_text() == (
        "fn compare(left: i32, right: i32): bool {\n"
        "    left>\n"
        "        right\n"
        "}\n"
        "type Item {\n"
        "    value: Heap<core.sync.atomic.AtomicUsize>\n"
        "    enabled: bool\n"
        "}\n"
        "fn selected(): i32 {\n"
        "    let result = match 1 {\n"
        "        0 => { 0 },\n"
        "        1 => { 1 },\n"
        "    }\n"
        "    result\n"
        "}\n"
        "fn returned(): i32 {\n"
        "    return match 1 {\n"
        "        0 => 0,\n"
        "        1 => 1,\n"
        "    }\n"
        "}\n"), edges.read_text()
    invoke(["fmt", edges, "--check"])


def lint_reports_semantic_findings():
    source = support.evidence / "lint.ny"
    source.write_text(
        "import core.iter.{Iterator, Iterable};\n"
        "copy enum Error { Bad }\n"
        "fn value(input: i32): i32 throws Error {\n"
        "    if input < 0 { throw Error.Bad }\n"
        "    input\n"
        "}\n"
        "fn spare(): i32 {\n"
        "    let unused = 1\n"
        "    var counter = 2\n"
        "    return counter\n"
        "    3\n"
        "}\n"
        "@allow(unused-binding)\n"
        "fn quiet(): i32 {\n"
        "    let ignored = 1\n"
        "    0\n"
        "}\n"
        "fn main(): i32 {\n"
        "    capture value(1)\n"
        "    let _ = capture value(2)\n"
        "    0\n"
        "}\n")
    text = invoke(["lint", source], 0,
                  ["warning[unused-binding]", "binding 'unused'",
                   "warning[unused-mutability]", "'var counter'",
                   "warning[unused-import]", "core.iter.Iterator",
                   "core.iter.Iterable", "warning[unreachable-code]",
                   "warning[unused-outcome]"])
    # The function-level @allow wins; discarded results and `_` are fine.
    assert "'ignored'" not in text, text
    invoke(["lint", source, "--deny", "unused-outcome"], 1,
           ["error[unused-outcome]", "warning[unused-binding]"])
    findings = invoke_json(["lint", source, "--format", "json",
                            "--deny", "unused-outcome"], 1)
    outcome = next(item for item in findings
                   if item["code"] == "unused-outcome")
    assert outcome["level"] == "deny"
    span = outcome["span"]
    assert Path(span["file"]) == source
    assert "capture value(1)" in source.read_text()[span["begin"]:span["end"]]
    assert "Outcome" in outcome["message"]
    assert invoke_json(["lint", source, "--format", "json",
                        "--allow", "warnings"]) == []
    invoke(["lint", source, "--deny", "warnings", "--allow", "unused-import"], 1,
           ["error[unused-binding]"])
    text = invoke(["lint", source, "--allow", "warnings"])
    assert "warning[" not in text and "error[" not in text, text
    # Lint runs the whole front end: a type error is an ordinary error.
    broken = support.evidence / "broken-lint.ny"
    broken.write_text("fn main(): i32 {\n    true\n}\n")
    invoke(["lint", broken], 1, ["error[type]"])
    invoke(["lint", source, "--deny", "no-such-rule"], 2)


def lint_reports_implicit_argument_access():
    source = support.evidence / "argument-access.ny"
    text = (
        "fn change(mut value: i32, amount: i32) { value += amount }\n"
        "fn bump(mut value: i32) { value += 1 }\n"
        "fn consume<T>(take value: T): T { take value }\n"
        "fn copy_value(value: i32): i32 { value }\n"
        "@allow(implicit_argument_access)\n"
        "fn quiet(mut quiet_value: i32) { bump(quiet_value) }\n"
        "fn main(): i32 {\n"
        "    var state = 0\n"
        "    change(amount: 2, value: (state))\n"
        "    change(mut state, 1)\n"
        "    let indirect: fn(mut i32): Unit = bump\n"
        "    var via_pointer = 0\n"
        "    indirect(via_pointer)\n"
        "    var values = [0, 0]\n"
        "    let index = 1usize\n"
        "    indirect(values[index])\n"
        "    let moved = 3\n"
        "    let _ = consume<i32>(moved)\n"
        "    let explicit = 4\n"
        "    let _ = consume<i32>((take explicit))\n"
        "    let _ = consume<i32>(5)\n"
        "    copy_value(state) + via_pointer\n"
        "}\n")
    source.write_text(text)
    command = ["lint", source, "--format", "json"]
    rule = "implicit-argument-access"
    findings = invoke_json(command)
    assert [
        (text[item["span"]["begin"]:item["span"]["end"]], item["message"])
        for item in findings if item["code"] == rule
    ] == [
        ("(state)", "this argument is implicitly borrowed exclusively"),
        ("via_pointer", "this argument is implicitly borrowed exclusively"),
        ("values[index]", "this argument is implicitly borrowed exclusively"),
        ("moved", "this argument is implicitly consumed"),
    ], findings
    assert not any(item["code"] == rule
                   for item in invoke_json([*command, "--allow", rule]))
    invoke_json([*command, "--deny", rule], 1)


def run_forwards_args_and_exit_status():
    directory = support.evidence / "run-case"
    directory.mkdir()
    program = directory / "echo.ny"
    program.write_text(
        "fn main(): i32 {\n"
        "    let args = std.env.args()\n"
        "    std.io.print(\"hello from run\\n\")\n"
        "    if args.len() != 3usize { return 1 }\n"
        "    if !args[1usize].as_os_str().same(std.ffi.os_str_from_text(\"one\")) { return 2 }\n"
        "    if !args[2usize].as_os_str().same(std.ffi.os_str_from_text(\"--two\")) { return 3 }\n"
        "    42\n"
        "}\n")
    before = sorted(os.listdir(directory))
    invoke(["run", program, "--", "one", "--two"], 42, "hello from run")
    invoke(["run", program], 1, "hello from run")
    assert sorted(os.listdir(directory)) == before, "run left files behind"
    program.write_text('fn main(): i32 { panic("run panic") }\n')
    invoke(["run", program], 101, "run panic")


def test_reports_pass_fail_ignored_and_isolates_panics():
    source = support.evidence / "tests.ny"
    source.write_text(TEST_SOURCE)
    text = invoke(["test", source], 1, [
        "running 5 tests", "test passes ... ok", "test panics ... FAILED",
        "test skipped ... ignored, slow", "test expects_panic ... ok",
        "test returns_failure ... FAILED", "boom",
        "2 passed; 2 failed; 1 ignored"])
    assert "must not run" not in text, text
    invoke(["test", source, "--include-ignored", "--jobs", "1"], 1,
           ["test skipped ... FAILED", "2 passed; 3 failed; 0 ignored"])
    invoke(["test", source, "--ignored"], 1,
           ["test skipped ... FAILED", "0 passed; 1 failed; 0 ignored"])


def test_filter_exact():
    source = support.evidence / "tests.ny"
    source.write_text(TEST_SOURCE)
    invoke(["test", source, "pass"], 0,
           ["test passes ... ok", "1 passed; 0 failed; 0 ignored",
            "4 filtered out"])
    invoke(["test", source, "--exact", "pass"], 0,
           ["running 0 tests", "0 passed; 0 failed; 0 ignored"])
    invoke(["test", source, "--exact", "passes", "expects_panic"], 0,
           "2 passed; 0 failed; 0 ignored")


def harness_quoted_names():
    source = support.evidence / "quoted-tests.ny"
    source.write_text(
        '@test\nfn `if`() {}\n'
        'module `loop` {\n@test\nfn `while`() {}\n}\n'
        '@bench\nfn `else`() {}\n')
    invoke(["test", source], 0,
           ["test if ... ok", "test loop.while ... ok",
            "2 passed; 0 failed; 0 ignored"])
    invoke(["bench", source], 0, ["bench else ... ", "1 measured; 0 failed"])


def bench_reports_timing():
    source = support.evidence / "bench.ny"
    source.write_text(
        "@bench\n"
        "fn spin() {\n"
        "    var i = 0u32\n"
        "    while i < 100u32 { i += 1u32 }\n"
        "}\n"
        "@bench\n"
        "@ignore\n"
        "fn skipped() {}\n")
    invoke(["bench", source], 0,
           ["bench spin ... ", "ns/iter (median of 11 samples",
            "bench skipped ... ignored", "1 measured; 0 failed; 1 ignored"])
    invoke(["bench", source, "--exact", "other"], 0, "0 measured")
    # A result passes through core::hint::black_box, so returned work is kept.
    kept = support.evidence / "kept.ny"
    kept.write_text(
        "@bench\n"
        "fn total(): u64 {\n"
        "    var sum = 0u64\n"
        "    var i = core.hint.black_box(0u64)\n"
        "    while i < 1000u64 { sum = (sum ^ i) * 1099511628211u64; i += 1u64 }\n"
        "    sum\n"
        "}\n")
    text = invoke(["bench", kept], 0, "bench total ... ")
    median = float(re.search(r"total \.\.\. ([0-9.]+) ns/iter", text).group(1))
    # 1000 dependent multiplies cannot fold or vanish (~1 ns each).
    assert median > 100, text


def find_dwarfdump():
    for base in (support.nylon, Path(__file__).resolve()):
        for parent in base.parents:
            # Pinned toolchains of several hosts may sit side by side; take
            # the one that runs here.
            for tool in sorted(parent.glob(".tools/*/llvm/bin/llvm-dwarfdump")):
                try:
                    processes.run([str(tool), "--version"], check=True,
                                   capture_output=True)
                    return tool
                except (OSError, subprocess.SubprocessError):
                    continue
    return shutil.which("llvm-dwarfdump")


def debug_info():
    dwarfdump = find_dwarfdump()
    if dwarfdump is None:
        print("SKIP debug_info: llvm-dwarfdump not found")
        return
    source = support.evidence / "debuggee.ny"
    source.write_text(
        "macro twice { ($x:expr) => { $x * 2 }; }\n"
        "type Pair<T> { first: T; second: T }\n"
        "interface DebugReadable { fn read_value(): i32; }\n"
        "type DebugValue { value: i32 }\n"
        "extend DebugValue implements DebugReadable {\n"
        "    fn read_value(): i32 { self.value }\n"
        "}\n"
        "type DebugOwner { value: i32 }\n"
        "@layout(C,u8)\n"
        "copy enum Choice { Empty = 7; Value(i64) = 9 }\n"
        "fn add_up(base: i32): i32 {\n"
        "    let doubled: i32 = twice!(base)\n"
        "    doubled + 1\n"
        "}\n"
        "fn first(read values: [i32]): i32 { values[0] }\n"
        "async fn debug_inner(): i32 { 3 }\n"
        "async fn debug_coroutine(): i32 {\n"
        "    let saved: i32 = 4\n"
        "    let resumed = await debug_inner()\n"
        "    saved + resumed\n"
        "}\n"
        "fn scope_probe(): i32 {\n"
        "    let shadowed: i32 = 1\n"
        "    let inner: i32 = {\n"
        "        let shadowed: i32 = 2\n"
        "        shadowed\n"
        "    }\n"
        "    inner + shadowed\n"
        "}\n"
        "fn move_probe(): i32 {\n"
        "    let original = DebugOwner(3)\n"
        "    let moved = take original\n"
        "    moved.value\n"
        "}\n"
        "@inline(always)\n"
        "fn inline_increment(value: i32): i32 { value + 1 }\n"
        "@inline(never)\n"
        "fn inline_boundary(value: i32): i32 { inline_increment(value) }\n"
        "fn main(): i32 {\n"
        "    let pair: Pair<i64> = Pair<i64>(20i64, 22i64)\n"
        "    let data: [i32; 1] = [42; 1]\n"
        "    let data_view: read [i32] = read data\n"
        "    let seed: i32 = 7\n"
        "    let closure = fn(): i32 { seed }\n"
        "    let concrete = DebugValue(1)\n"
        "    let erased: read any DebugReadable = read concrete\n"
        "    let inline_result = inline_boundary(core.hint.black_box(40))\n"
        "    let pending = debug_coroutine()\n"
        "    let choice = Choice.Value(42i64)\n"
        "    match choice {\n"
        "        Choice.Empty => 1,\n"
        "        Choice.Value(_) => add_up(20) - 41 + closure() - 7 + "
        "first(data_view) - 42 + scope_probe() - 3 + move_probe() - 3 + "
        "inline_result - 41 + erased.read_value() - 1\n"
        "    }\n"
        "}\n")
    plain = [support.evidence / "plain1.o", support.evidence / "plain2.o"]
    debug = [support.evidence / "debug1.o", support.evidence / "debug2.o"]
    debug_ir = support.evidence / "debug.ll"
    release = support.evidence / "debug-release.o"
    for output in plain:
        invoke(["build", source, "-o", output, "--emit", "object"])
    for output in debug:
        invoke(["build", source, "-o", output, "--emit", "object", "-g"])
    invoke(["build", source, "-o", debug_ir, "--emit", "llvm", "-g"])
    invoke(["build", source, "-o", release, "--emit", "object", "-g",
            "--profile", "release"])
    assert plain[0].read_bytes() == plain[1].read_bytes(), "plain object changed"
    assert debug[0].read_bytes() == debug[1].read_bytes(), "debug object changed"
    assert plain[0].read_bytes() != debug[0].read_bytes()
    # Without -g no DWARF or source path may appear. ELF objects still carry
    # the standard STT_FILE symbol naming the source's basename; Mach-O has none.
    plain_bytes = plain[0].read_bytes()
    assert str(source.parent).encode() not in plain_bytes, "source path in plain object"
    plain_info = processes.run([str(dwarfdump), "--debug-info", str(plain[0])],
                                text=True, capture_output=True, check=True).stdout
    assert "DW_TAG_compile_unit" not in plain_info, plain_info
    if not plain_bytes.startswith(b"\x7fELF"):
        assert b"debuggee.ny" not in plain_bytes, "source name in plain object"
    processes.run([str(dwarfdump), "--verify", str(debug[0])],
                   text=True, capture_output=True, check=True)
    info = processes.run([str(dwarfdump), "--debug-info", str(debug[0])],
                          text=True, capture_output=True, check=True).stdout
    assert "DW_TAG_compile_unit" in info, info
    assert "DW_TAG_subprogram" in info and '"add_up"' in info, info
    assert "DW_TAG_variable" in info and '"doubled"' in info, info
    assert "DW_TAG_formal_parameter" in info and '"base"' in info, info
    assert '"Pair<i64>"' in info, info
    assert re.search(r'DW_TAG_member(?:(?!DW_TAG_).)*"seed"',
                     info, re.DOTALL), info
    assert '"read [i32]"' in info, info
    assert '"read any DebugReadable"' in info
    assert re.search(r'DW_TAG_member(?:(?!DW_TAG_).)*"data_ptr"',
                     info, re.DOTALL), info
    assert re.search(r'DW_TAG_member(?:(?!DW_TAG_).)*"length"',
                     info, re.DOTALL), info
    assert re.search(r'DW_TAG_member(?:(?!DW_TAG_).)*"witness"',
                     info, re.DOTALL), info
    assert re.search(r'DW_TAG_member(?:(?!DW_TAG_).)*"alignment"',
                     info, re.DOTALL), info
    assert "NylonWitness<" in info, info
    assert '"method.0"' in info, info
    assert "DW_TAG_lexical_block" in info and info.count('"shadowed"') >= 2, info
    assert "DW_TAG_variant_part" in info and '"Value"' in info, info
    assert '"discriminant"' in info, info
    assert '"state"' in info and "await #1 (line " in info, info
    assert re.search(r'DW_TAG_member(?:(?!DW_TAG_).)*"saved"',
                     info, re.DOTALL), info
    for discriminant in ("7", "9"):
        assert re.search(r"DW_AT_discr_value\s*\(\s*(?:0x0*)?" +
                         discriminant + r"\b", info), info
    assert "debuggee.ny" in info, info
    ir_text = debug_ir.read_text()
    moved = re.search(r'(!\d+) = !DILocalVariable\(name: "original"', ir_text)
    assert moved, ir_text
    # A variable is declared on an address slot; moving it nulls the slot.
    slot = re.search(r'#dbg_declare\(ptr (%\d+), ' +
                     re.escape(moved.group(1)) + r',', ir_text)
    assert slot, ir_text
    assert re.search(r'store volatile ptr null, ptr ' + re.escape(slot.group(1)) +
                     r'\b', ir_text), ir_text
    release_info = processes.run(
        [str(dwarfdump), "--debug-info", str(release)],
        text=True, capture_output=True, check=True).stdout
    assert "DW_TAG_inlined_subroutine" in release_info, release_info
    assert '"inline_increment"' in release_info, release_info
    assert "DW_AT_call_file" in release_info and \
        "DW_AT_call_line" in release_info, release_info
    lines = processes.run([str(dwarfdump), "--debug-line", str(debug[0])],
                           text=True, capture_output=True, check=True).stdout
    invocation_line = next(i for i, line in enumerate(
        source.read_text().splitlines(), 1) if "twice!(base)" in line)
    assert any(row.split()[1:2] == [str(invocation_line)]
               for row in lines.splitlines()
               if row.startswith("0x")), lines
    return_line = next(i for i, line in enumerate(
        source.read_text().splitlines(), 1) if "doubled + 1" in line)
    assert any(row.split()[1:2] == [str(return_line)]
               for row in lines.splitlines()
               if row.startswith("0x")), lines


def find_lldb():
    candidates = []
    xcrun = shutil.which("xcrun")
    if xcrun:
        try:
            result = processes.run([xcrun, "--find", "lldb"], text=True,
                                    capture_output=True)
            if result.returncode == 0 and result.stdout.strip():
                candidates.append(result.stdout.strip())
        except (OSError, subprocess.SubprocessError):
            pass
    for base in (support.nylon, Path(__file__).resolve()):
        for parent in base.parents:
            candidates.extend(sorted(
                str(tool) for tool in
                parent.glob(".tools/*/llvm/bin/lldb")))
    if found := shutil.which("lldb"):
        candidates.append(found)
    for tool in dict.fromkeys(candidates):
        try:
            result = processes.run([tool, "--version"], capture_output=True)
            if result.returncode == 0:
                return tool
        except (OSError, subprocess.SubprocessError):
            continue
    return None


def debugger_workflow():
    lldb = find_lldb()
    if lldb is None:
        print("SKIP debugger_workflow: LLDB not found (xcrun or PATH/toolchain)")
        return

    source = support.evidence / "debuggee.ny"
    source.write_text(
        "import alloc.vec\nimport alloc.vec.List\n"
        "import core.future.{Context, Poll, noop_waker}\n"
        "import std.task\n"
        "interface DebugReadable { fn read_value(): i32; }\n"
        "type DebugValue { value: i32 }\n"
        "extend DebugValue implements DebugReadable {\n"
        "    fn read_value(): i32 { self.value }\n"
        "}\n"
        "@layout(C,u8)\n"
        "copy enum DebugChoice { Empty = 7; Value(i32) = 9 }\n"
        "async fn debug_coroutine(): i32 {\n"
        "    await task.yield_now();\n"
        "    42\n"
        "}\n"
        "fn inspect(base: i32): i32 {\n"
        "    let result = base + 1\n"
        "    result\n"
        "}\n"
        "fn main(): i32 {\n"
        "    var items = vec.new<i32>()\n"
        "    items.push(7)\n"
        "    let backing: [i32; 2] = [3; 2]\n"
        "    let slice: read [i32] = read backing\n"
        "    let choice = DebugChoice.Value(42)\n"
        "    let concrete = DebugValue(7)\n"
        "    let erased: read any DebugReadable = read concrete\n"
        "    var slot = core.pin.pin(debug_coroutine())\n"
        "    let waker = noop_waker()\n"
        "    var cx = Context.from_waker(read waker)\n"
        "    match take slot.as_mut().poll(mut cx) {\n"
        "        Poll.Pending => {},\n"
        "        Poll.Ready(_) => { return 1 }\n"
        "    }\n"
        "    let coroutine = unsafe { slot.as_mut().get_unchecked_mut() }\n"
        "    let result = inspect(41)\n"
        "    if result != 42 || items.len() != 1usize || "
        "slice.len() != 2usize { return 2 }\n"
        "    if erased.read_value() != 7 { return 3 }\n"
        "    match choice {\n"
        "        DebugChoice.Empty => 4,\n"
        "        DebugChoice.Value(value) => value - 42\n"
        "    }\n"
        "}\n")
    output = support.evidence / "debugger-workflow"
    invoke(["build", source, "-o", output, "-g", "--profile", "debug"])

    lines = source.read_text().splitlines()
    main_line = next(i for i, line in enumerate(lines, 1)
                     if "let result = inspect(41)" in line)
    inspect_line = next(i for i, line in enumerate(lines, 1)
                        if "let result = base + 1" in line)
    await_line = next(i for i, line in enumerate(lines, 1)
                      if "await task.yield_now()" in line)
    script = Path(__file__).resolve().parents[2] / "tools/debug/nylon_lldb.py"
    commands = [
        lldb, "--batch",
        "-o", f'command script import "{script}"',
        "-o", f"breakpoint set --file debuggee.ny --line {main_line}",
        "-o", f"breakpoint set --file debuggee.ny --line {inspect_line}",
        "-o", "run",
        "-o", "frame variable",
        "-o", "frame variable coroutine",
        "-o", "continue",
        "-o", "frame variable",
        "-o", "next",
        "-o", "frame variable",
        "-o", "continue",
        "--", str(output),
    ]
    result = processes.run(commands, text=True, capture_output=True)
    text = result.stdout + result.stderr
    assert result.returncode == 0, f"{commands}: {text}"
    assert "stop reason = breakpoint" in text, text
    assert f"debuggee.ny:{main_line}" in text, text
    assert f"debuggee.ny:{inspect_line}" in text, text
    assert "base = 41" in text and "result = 42" in text, text
    assert "List len=1 cap=" in text, text
    assert "slice len=2" in text, text
    assert "DebugChoice" in text and "Value" in text, text
    assert "read any DebugReadable" in text and "erased data=" in text, text
    assert f"state = await #1 (line {await_line})" in text, text
    assert "exited with status = 0" in text, text


def doc_writes_deterministic_html():
    source = support.evidence / "maths.ny"
    source.write_text(DOC_SOURCE)
    first, second = support.evidence / "doc-a", support.evidence / "doc-b"
    invoke(["doc", source, "-o", first], 0, "documented 1 module")
    invoke(["doc", source, "-o", second], 0, "documented 1 module")
    names = sorted(path.name for path in first.iterdir())
    assert names == ["index.html", "maths.html", "search-index.js",
                     "search-index.json", "search.js", "style.css"], names
    for name in names:
        assert (first / name).read_bytes() == (second / name).read_bytes(), name
    page = (first / "maths.html").read_text()
    for needle in ["<h1>maths</h1>", "Use <code>add</code> to sum.",
                   "Adds two numbers.",
                   '<pre class="sig"><code>pub fn add(a: i32, b: i32): i32'
                   "</code></pre>", "<figcaption>compile_fail(type)"]:
        assert needle in page, needle
    # Non-nylon fences are shown as text; hidden lines, bodies and private
    # items stay out of the page.
    assert "not code" in page
    for needle in ["unused", "a + b", "private_helper"]:
        assert needle not in page, needle
    assert "maths" in (first / "index.html").read_text()
    search = json.loads((first / "search-index.json").read_text())
    assert {"name": "maths.add", "href": "maths.html#add"} in search
    invoke(["doc", source, "-o", first, "--private"], 0)
    assert "private_helper" in (first / "maths.html").read_text()
    # A source that does not parse is reported, not documented.
    broken = support.evidence / "broken.ny"
    broken.write_text("pub fn (\n")
    invoke(["doc", broken, "-o", support.evidence / "doc-c"], 1, "error[parse]")


def doc_resolves_dependency_links_and_warns():
    app = packages("path-dependency/app")
    source = app / "src/main.ny"
    source.write_text(
        "/// Links: [mathlib.twice.double], `mathlib.answer`, and "
        "a missing [missing.item].\n" +
        source.read_text())
    mathlib_source = app.parent / "mathlib/src/lib.ny"
    mathlib_text = mathlib_source.read_text()
    assert "pub fn answer" in mathlib_text
    # Cross-package links need a public path to the target.
    mathlib_source.write_text(mathlib_text.replace(
        "pub fn answer",
        "/// Transitive dependency link: [units.base].\npub fn answer").replace(
            "\nmodule twice", "\npub module twice"))
    output = support.evidence / "doc-package"
    text = invoke(["doc", app, "--offline", "--private", "-o", output],
                  0, "warning[doc-link]")
    assert "unresolved documentation reference 'missing.item'" in text, text
    page = (output / "main.html").read_text()
    assert '<a href="mathlib.twice.html#double">mathlib.twice.double</a>' in page
    assert '<a href="mathlib.html#answer">mathlib.answer</a>' in page
    math_page = (output / "mathlib.html").read_text()
    assert '<a href="units.html#base">units.base</a>' in math_page


def doc_standalone_warning_sources():
    first, second = support.evidence / "a.ny", support.evidence / "b.ny"
    first.write_text(
        "macro identity { ($value:expr) => { $value }; }\n"
        "/// [first_missing]\n"
        "pub fn first(): i32 { identity!(1) }\n")
    second.write_text(
        "/// [second_missing]\n"
        "pub fn second(): i32 { 2 }\n")
    text = invoke(["doc", first, second, "-o", support.evidence / "doc-multi"], 0,
                  ["documented 2 modules", "first_missing", "second_missing"])
    assert re.search(r"a\.ny:2:\d+: warning\[doc-link\].*first_missing", text), text
    assert re.search(r"b\.ny:1:\d+: warning\[doc-link\].*second_missing", text), text
    second.write_text("pub fn (\n")
    text = invoke(["doc", first, second, "-o", support.evidence / "doc-partial"], 1,
                  "error[parse]")
    assert re.search(r"b\.ny:1:\d+: error\[parse\]", text), text


def doctests_run_isolated_examples():
    source = support.evidence / "maths.ny"
    source.write_text(DOC_SOURCE)
    text = invoke(["test", source], 1, [
        "Doc-tests", "test maths - add (line 8) ... ok",
        "test maths - twice (line 16) ... FAILED", "doc boom",
        "test maths - twice (line 20) ... ok, failed to compile as declared",
        "test maths - twice (line 24) ... ok",
        "test maths - twice (line 28) ... ok, compiled, not run",
        "4 passed; 1 failed; 0 ignored"])
    assert "not code" not in text, text
    invoke(["test", source, "--doc", "add"], 0,
           ["test maths - add (line 8) ... ok", "1 passed; 0 failed",
            "4 filtered out"])
    # An example that is not valid nylon fails alone; the others still run.
    source.write_text(DOC_SOURCE.replace("panic(\"expected\")",
                                         "let = ;"))
    invoke(["test", source, "--doc"], 1,
           ["test maths - add (line 8) ... ok",
            "test maths - twice (line 24) ... FAILED",
            "the example does not compile"])


def test_json_timeout_and_modules():
    source = support.evidence / "module-tests.ny"
    source.write_text(
        "module extras;\n"
        "module inline_tests {\n"
        "    @test\n"
        "    fn inline_passes() {}\n"
        "    @bench\n"
        "    fn inline_bench() {}\n"
        "}\n"
        "@test\n"
        "fn top_level() {}\n"
        "@test\n"
        "fn panic_report() { panic(\"json panic\") }\n"
        "@test\n"
        "fn hangs() { loop {} }\n"
        "@bench\n"
        "fn root_bench() {}\n")
    (support.evidence / "extras.ny").write_text(
        "/// Module docs.\n"
        "///\n"
        "/// ```\n"
        "/// if value() != 1 { panic(\"bad module doctest\") }\n"
        "/// ```\n"
        "fn value(): i32 { 1 }\n"
        "@test\n"
        "fn sub_passes() {}\n"
        "@bench\n"
        "fn sub_bench() {}\n")

    events = invoke_json(
        ["test", source, "--format", "json", "--timeout", "1", "--jobs", "2"],
        1)
    assert events[0]["event"] == "suite"
    assert events[-1]["event"] == "summary"
    expected_keys = {
        "suite": ["event", "name", "total", "filtered"],
        "test": ["event", "name", "outcome", "duration_ns", "output",
                  "message"],
        "summary": ["event", "passed", "failed", "ignored", "terminated",
                     "infrastructure_failures", "timed_out", "filtered"],
    }
    for event in events:
        assert list(event) == expected_keys[event["event"]], event
    outcomes = {event["name"]: event for event in events
                 if event["event"] == "test"}
    assert outcomes["inline_tests.inline_passes"]["outcome"] == "passed"
    assert outcomes["extras.sub_passes"]["outcome"] == "passed"
    assert outcomes["panic_report"]["output"].find("json panic") >= 0
    assert outcomes["hangs"]["outcome"] == "timed_out"
    assert any(event["event"] == "summary" and event["timed_out"] == 1
                for event in events), events

    benches = invoke_json([
        "bench", source, "--format", "json", "--exact",
        "inline_tests.inline_bench", "extras.sub_bench"])
    assert benches[0]["event"] == "suite"
    assert benches[-1]["event"] == "summary"
    measured = {event["name"] for event in benches
                if event.get("outcome") == "measured"}
    assert measured == {"inline_tests.inline_bench",
                        "extras.sub_bench"}, benches

    doctests = invoke_json(["test", source, "--doc", "--format", "json"])
    assert doctests[0]["event"] == "suite"
    assert doctests[-1]["event"] == "summary"
    assert any(
        event["event"] == "test" and event["name"].startswith("extras - ") and
        event["outcome"] == "passed" for event in doctests
    ), doctests


def driver_output_preserves_imports():
    directory = packages("driver-contracts/output-alias")
    main, helper = directory / "main.ny", directory / "helper.ny"
    original = helper.read_bytes()
    for flags in (["--no-cache"], []):
        if not flags:
            invoke(["build", main, "--emit", "object", "-o",
                    support.evidence / "warm.o"])
        invoke(["build", main, "--emit", "object", "-o", helper, *flags], 1,
               ["error[io]", "output would overwrite the source"])
        assert helper.read_bytes() == original
    standalone = ["build", main, "--standalone", "--emit", "object", "-o"]
    warm_dir = support.evidence / "warm-output"
    warm_dir.mkdir()
    warm_output = warm_dir / helper.name
    invoke([*standalone, warm_output])
    warm_output.unlink()
    invoke([*standalone, warm_output, "--explain"],
           contains="compile and link skipped")
    warm_output.unlink()
    os.link(helper, warm_output)
    invoke([*standalone, warm_output], 1, "output would overwrite the source")
    assert os.path.samefile(warm_output, helper) and helper.read_bytes() == original
    if os.name == "posix":
        warm_output.unlink()
        warm_output.symlink_to(helper)
        invoke([*standalone, warm_output], 1, "output would overwrite the source")
        assert warm_output.is_symlink() and helper.read_bytes() == original
    library = support.evidence / "output-library"
    shutil.copytree(Path(__file__).resolve().parents[2] / "library" / "core",
                    library / "core")
    program = support.evidence / "library-output.ny"
    program.write_text('fn main(): i32 { "x".len() as i32 - 1 }\n')
    core = library / "core" / "module.ny"
    kept = core.read_bytes()
    core_link = support.evidence / "core-link"
    os.link(core, core_link)
    for output in (core, core_link):
        invoke(["build", program, "--standalone", "--library-dir", library,
                "-o", output], 1, ["error[io]", "output would overwrite the source"])
    assert core.read_bytes() == kept
    linked, ir = directory / "helper.o", directory / "helper.ll"
    os.link(helper, linked)
    ir.write_bytes(b"preserved IR output\n")
    (directory / "nylon.pkg").write_text(
        'name: "output-alias"\nversion: "0.1.0"\nentry: "main.ny"\n'
        'emit: ["object", "llvm"]\n')
    invoke(["build", directory, "-o", directory / "helper"], 1,
           ["error[io]", "output would overwrite the source"])
    assert os.path.samefile(linked, helper)
    assert helper.read_bytes() == linked.read_bytes() == original
    assert ir.read_bytes() == b"preserved IR output\n"
    if os.name == "posix":
        alias = directory / "alias.o"
        alias.symlink_to(helper)
        target = os.readlink(alias)
        invoke(["build", main, "--emit", "object", "-o", alias], 1,
               ["error[io]", "output would overwrite the source"])
        assert alias.is_symlink() and os.readlink(alias) == target
        assert helper.read_bytes() == original
    if sys.platform == "darwin":
        bundle = directory / "preserved"
        tree = Path(str(bundle) + ".dSYM")
        tree.mkdir()
        for source in (main, helper):
            shutil.copy2(source, tree / source.name)
        saved = {p.name: p.read_bytes() for p in (tree / main.name,
                                                 tree / helper.name)}
        invoke(["build", tree / main.name, "-o", bundle, "-g"], 1,
               ["error[io]", "output would overwrite the source"])
        assert {name: (tree / name).read_bytes() for name in saved} == saved


def driver_panic_rejects_other_signals():
    if os.name != "posix":
        print("SKIP driver_panic_rejects_other_signals: hosted POSIX signals")
        return
    directory = packages("driver-contracts/panic-verdict")
    source = directory / "fatal-signal.ny"
    original = source.read_text()
    # A sanitized runtime would report the raised signal instead of dying of it.
    os.environ["ASAN_OPTIONS"] = ":".join(filter(None, (
        os.environ.get("ASAN_OPTIONS"), "handle_segv=0", "handle_sigill=0")))
    for number in (11, 4):
        source.write_text(original.replace("raise(11)", f"raise({number})"))
        events = invoke_json(["test", source, "--format", "json"], 1)
        tests = [e for e in events if e["event"] == "test"]
        assert len(tests) == 1 and tests[0]["outcome"] == "terminated", events
        assert events[-1]["event"] == "summary", events
        assert events[-1]["passed"] == 0 and events[-1]["terminated"] == 1
        assert events[-1]["infrastructure_failures"] == 0
    events = invoke_json(["test", directory / "expected-abort.ny",
                          "--format", "json"])
    assert [e["outcome"] for e in events if e["event"] == "test"] == ["passed"]
    assert events[-1]["passed"] == 1 and events[-1]["terminated"] == 0


def driver_compile_fail_requires_checking():
    source = packages("driver-contracts/compile-fail-link.ny")
    events = invoke_json(["test", source, "--doc", "--format", "json"], 1)
    tests = [e for e in events if e["event"] == "test"]
    assert len(tests) == 1 and tests[0]["outcome"] == "failed", events
    assert "expected phase" in tests[0]["message"], tests
    assert re.search(r"(?m)^[^\n]*error\[link\]:", tests[0]["output"]), tests
    assert "missing_doctest_symbol" in tests[0]["output"], tests
    assert "failed to compile as declared" not in tests[0]["message"]
    controls = support.evidence / "checking-doctests.ny"
    arch = os.uname().machine if os.name == "posix" else ""
    unsupported = ("_mm_aesenc_si128" if arch == "x86_64" else
                   "vaeseq_u8" if arch in ("aarch64", "arm64") else None)
    architecture = "x86_64" if arch == "x86_64" else "aarch64"
    controls_list = [
            ("compile_fail", "let value: i32 = true", 0),
            ("compile_fail(type)", 'let value: i32 = "error[internal]"', 0),
            ("compile_fail(lex)", 'let value = "', 0),
            ("compile_fail(parse)", "let = ;", 0),
            ("compile_fail", "let value: i32 = 42", 1)]
    if unsupported:
        controls_list.append(("compile_fail",
            f"unsafe {{ core.arch.{architecture}.{unsupported}() }};", 1))
    for fence, body, expected in controls_list:
        controls.write_text(
            f"/// ```{fence}\n/// {body}\n/// ```\npub fn documented() {{}}\n")
        events = invoke_json(["test", controls, "--doc", "--format", "json"],
                             expected)
        tests = [e for e in events if e["event"] == "test"]
        assert len(tests) == 1, events
        assert tests[0]["outcome"] == ("passed" if expected == 0 else "failed")
        if expected == 0:
            assert tests[0]["message"] == "failed to compile as declared"
        elif "core.arch" in body:
            assert re.search(r"(?m)^[^\n]*error\[feature\]: "
                             r"unsupported architecture operation",
                             tests[0]["output"]), tests


def driver_feature_backtracks():
    root = packages("driver-contracts/feature-backtracking")
    app = root / "app"
    build_and_run(app)
    lock = lock_of(app)
    assert re.search(r'name: "widget"\s+version: "1\.0\.0"', lock), lock
    assert not re.search(r'name: "widget"\s+version: "2\.0\.0"', lock), lock
    edit(root / "registry/widget/1.0.0/nylon.pkg",
         "features { old_api: [] }", "")
    (app / "nylon.lock").unlink()
    invoke(["check", app], 1, ["error[package]", "has no feature 'old_api'"])


def driver_git_host_outputs_preserve_package_paths():
    if os.name != "posix":
        print("SKIP driver_git_host_outputs_preserve_package_paths: POSIX views")
        return
    base = packages("driver-contracts/git-script")
    host = packages("driver-contracts/git-script-host")
    shutil.copytree(base, host)
    for root in (base, host):
        repository, app = root / "repository", root / "app"

        def git(directory, *arguments):
            return processes.run(["git", "-C", directory, *arguments],
                                 check=True, capture_output=True,
                                 text=True).stdout.strip()

        if root == host:
            manifest = repository / "nylon.pkg"
            manifest.write_text(manifest.read_text() +
                '"build-dependencies" {\n'
                ' helper { path: "nested/helper", features: ["host"], '
                'default_features: false }\n}\n')
            for name in ("build.ny", "macros/git_value.ny"):
                edit(repository / name, "fn run(): i32 throws Error {\n",
                     "fn run(): i32 throws Error {\n"
                     "    if helper.answer() != 7 { return 1 }\n")
            output_root = root / "tool-outputs"
            output_root.mkdir()
            (app / "build").symlink_to(output_root, target_is_directory=True)
        alias = root / "selected-checkout"
        (repository / "absolute-spec.txt").symlink_to(alias / "spec.txt")
        (repository / "namespace").symlink_to("nested", target_is_directory=True)
        (repository / "build.ny").chmod(0o755)
        git(repository, "init")
        git(repository, "checkout", "-b", "main")
        git(repository, "config", "user.name", "nylon package test")
        git(repository, "config", "user.email", "packages-test@example.invalid")
        git(repository, "add", ".")
        git(repository, "commit", "--no-gpg-sign", "-m", "script and macro inputs")
        revision = git(repository, "rev-parse", "HEAD")
        url = repository.as_uri()
        edit(app / "nylon.pkg", "__GIT_URL__", url)
        source_root = (support.evidence / "cache/sources/git/checkouts" /
                       hashlib.sha256(url.encode()).hexdigest())
        checkout = source_root / revision
        checkout.parent.mkdir(parents=True, exist_ok=True)
        processes.run(["git", "clone", "--no-hardlinks", "--", repository,
                       checkout], check=True, capture_output=True)
        git(checkout, "checkout", "--detach", revision)
        alias.symlink_to(checkout, target_is_directory=True)
        outside = source_root / "outside"
        shutil.copytree(root / "outside", outside)
        outside_bytes = (outside / "input.txt").read_bytes()
        names = git(checkout, "ls-files", "-z").rstrip("\0").split("\0")

        def snapshot():
            return {name: (os.readlink(checkout / name)
                           if (checkout / name).is_symlink()
                           else (checkout / name).read_bytes(),
                           (checkout / name).lstat().st_mode)
                    for name in names}

        original = snapshot()
        build_and_run(app)
        lock = lock_of(app)
        views = sorted(p.resolve() for p in
                       (app / "build/nylon/package-work").glob("*/tree"))
        copies = [view / checkout.relative_to(checkout.anchor)
                  for view in views]
        assert copies and all((copy / ".git").is_dir() for copy in copies)
        for copy in copies:
            assert Path(git(copy, "rev-parse", "--show-toplevel")).resolve() == copy
            assert git(copy, "rev-parse", "HEAD") == revision
            for name in names:
                selected, staged = checkout / name, copy / name
                if not selected.is_symlink():
                    assert staged.read_bytes() == selected.read_bytes(), name
                    assert staged.stat().st_mode == selected.stat().st_mode, name
                    assert not os.path.samefile(staged, selected), name
            assert (copy / "absolute-spec.txt").resolve() == copy / "spec.txt"
            assert (copy / "namespace").resolve() == copy / "nested"
        for _ in range(2):
            text, binary = explained(app, "--offline", "--locked")
            assert exit_code(binary) == 0
            for tool in ("build script of 'generated-git'",
                         "build script of 'helper'", "procedural macro 'git_value!'"):
                assert any(tool in line and "reused (declared reproducible" in line
                           for line in text.splitlines()), text
            assert lock_of(app) == lock
            assert sorted(p.resolve() for p in
                          (app / "build/nylon/package-work").glob("*/tree")) == views
        copied_input = copies[0] / "spec.txt"
        untouched = copied_input.stat()
        build_and_run(app, "--offline", "--locked")
        current = copied_input.stat()
        assert (current.st_ino, current.st_mtime_ns) == (
            untouched.st_ino, untouched.st_mtime_ns)
        if root == host:
            generated = [p.read_text() for copy in copies
                         if (p := copy / "nested/helper/build/nylon/out/nested.ny").is_file()]
            assert "pub fn value(): i32 { 7 }\n" in generated, generated
            assert "pub fn value(): i32 { 42 }\n" in generated, generated
        copied_stamp = copied_input.stat()
        copied_input.write_bytes(b"X" * copied_stamp.st_size)
        copied_input.chmod(0o700)
        os.utime(copied_input, ns=(copied_stamp.st_atime_ns,
                                 copied_stamp.st_mtime_ns))
        build_and_run(app, "--offline", "--locked")
        assert copied_input.read_bytes() == (checkout / "spec.txt").read_bytes()
        assert copied_input.stat().st_mode == (checkout / "spec.txt").stat().st_mode
        copied_input.unlink()
        copied_input.symlink_to(checkout / "spec.txt")
        build_and_run(app, "--offline", "--locked")
        assert not copied_input.is_symlink()
        assert not os.path.samefile(copied_input, checkout / "spec.txt")
        copied_input.unlink()
        os.link(checkout / "spec.txt", copied_input)
        build_and_run(app, "--offline", "--locked")
        assert not os.path.samefile(copied_input, checkout / "spec.txt")
        generated = [p for copy in copies
                     if (p := copy / "build/nylon/out/generated.ny").is_file()]
        assert generated
        generated[0].write_text("invalid generated output\n")
        text, binary = explained(app, "--offline", "--locked")
        assert exit_code(binary) == 0
        assert any("build script of 'generated-git'" in line and "rerun (" in line
                   for line in text.splitlines()), text
        assert snapshot() == original and git(checkout, "rev-parse", "HEAD") == revision
        assert git(checkout, "status", "--porcelain", "--untracked-files=all") == ""
        assert (outside / "input.txt").read_bytes() == outside_bytes
        destination = checkout / "attempt.o"
        invoke(["build", app, "--emit", "object", "-o", destination], 1,
               ["error[io]", "output would overwrite the source"])
        assert not destination.exists() and snapshot() == original
        untracked = checkout / "untracked.ny"
        untracked.write_text("pub fn injected(): i32 { 0 }\n")
        invoke(["check", app, "--offline", "--locked"], 1,
               "cached checkout contains modified or untracked files")
        untracked.unlink()
        tracked = checkout / "spec.txt"
        saved = tracked.read_bytes()
        tracked.write_bytes(saved + b"// dirty\n")
        try:
            invoke(["check", app, "--offline", "--locked"], 1,
                   "cached checkout contains modified or untracked files")
        finally:
            tracked.write_bytes(saved)
        assert snapshot() == original
        edit(repository / "spec.txt", "{ 42 }", "{ 43 }")
        git(repository, "add", "spec.txt")
        git(repository, "commit", "--no-gpg-sign", "-m", "changed declared input")
        changed = git(repository, "rev-parse", "HEAD")
        assert changed != revision
        alias.unlink()
        alias.symlink_to(source_root / changed, target_is_directory=True)
        text, binary = explained(app)
        assert exit_code(binary) == 2, text
        assert changed in lock_of(app) and lock_of(app) != lock
        assert snapshot() == original
        assert git(checkout, "rev-parse", "HEAD") == revision
        assert git(checkout, "status", "--porcelain", "--untracked-files=all") == ""
        assert (outside / "input.txt").read_bytes() == outside_bytes


def driver_host_scripts_consume_generated_context():
    root = packages("driver-contracts/host-script-order")
    app = root / "app"
    build_and_run(app)
    bridge = root / "bridge"
    (bridge / "src").mkdir(parents=True)
    (bridge / "nylon.pkg").write_text(
        'name: "bridge"\nversion: "0.1.0"\nkind: "library"\n'
        'dependencies { helper { path: "../helper" } }\n')
    (bridge / "src/lib.ny").write_text(
        "pub fn answer(): i32 { helper.answer() }\n")
    edit(app / "nylon.pkg", 'helper { path: "../helper" }',
         'bridge { path: "../bridge" }')
    edit(app / "build.ny", "helper.answer()", "bridge.answer()")
    build_and_run(app)


def host_dependency_script_uses_host_target():
    if sys.platform != "linux" or os.uname().machine != "x86_64":
        return
    cross = "arm64-apple-macosx15.0"
    root = packages("driver-contracts/host-script-order")
    app = root / "app"
    helper = root / "helper"
    probe = (
        'fn main(): i32 {\n'
        '    match std.env.var_os(std.ffi.os_str_from_text("NYLON_TARGET")) {\n'
        f'        present(value) => {{ if value.as_os_str().same(std.ffi.os_str_from_text("{cross}")) '
        '{ return BAD } },\n'
        '        none => { return 9 }\n'
        '    }\n'
        '    std.io.print("nylon:feature=ready\\n")\n'
        '    0\n'
        '}\n')
    (helper / "build.ny").write_text(probe.replace("return BAD", "return 7"))
    (app / "build.ny").write_text(
        probe.replace("if value.as_os_str()", "if !value.as_os_str()")
             .replace("return BAD", "return 8"))
    invoke(["check", app, "--target", cross])


def host_tool_contexts_keep_target_outputs_separate():
    if sys.platform != "linux" or os.uname().machine != "x86_64":
        return
    root = packages("driver-contracts/host-contexts")
    app = root / "app"
    build_and_run(app)
    cross = "aarch64-unknown-linux-gnu"
    for name, expected in (("helper/build.ny", "x86_64-unknown-linux-gnu"),
                           ("app/build.ny", cross),
                           ("genfn/macros/make.ny", "x86_64-unknown-linux-gnu")):
        script = root / name
        text = script.read_text().replace("fn main(): i32 {\n",
            'fn main(): i32 {\n'
            '    match std.env.var_os(std.ffi.os_str_from_text("NYLON_TARGET")) {\n'
            f'        present(value) => {{ if !value.as_os_str().same(std.ffi.os_str_from_text("{expected}")) '
            '{ return 7 } },\n'
            '        none => { return 8 }\n'
            '    }\n')
        script.write_text(text)
    invoke(["check", app, "--target", cross])


def host_script_link_libraries_invalidate_executable_cache():
    app = packages("driver-contracts/link-library-cache")
    links = app / "link.txt"
    links.write_text("m\ndl\n")
    text, output = explained(app)
    assert "nylon: cache miss" in text and "nylon: cache stored" in text, text
    assert exit_code(output) == 0
    text, _ = explained(app)
    assert "nylon: cache hit" in text, text
    links.write_text("dl\nm\n")
    text, output = explained(app)
    assert "nylon: cache miss" in text and "nylon: cache stored" in text, text
    assert exit_code(output) == 0
    text, _ = explained(app)
    assert "nylon: cache hit" in text, text
    text, _ = explained(app, "--emit", "object")
    assert "nylon: cache miss" in text and "nylon: cache stored" in text, text
    text, _ = explained(app, "--emit", "object")
    assert "nylon: cache hit" in text, text
    links.write_text("m\n")
    text, _ = explained(app, "--emit", "object")
    assert "nylon: cache hit" in text, text
    text, output = explained(app)
    assert "nylon: cache miss" in text and "nylon: cache stored" in text, text
    assert exit_code(output) == 0


def driver_docs_preserve_target_cfg():
    app = packages("driver-contracts/doc-target-cfg")
    source = app / "src/main.ny"
    original = source.read_text()
    for index, predicate in enumerate((
            'target_os = "linux"', 'target_arch = "x86_64"',
            'target_pointer_width = "64"', 'target_endian = "little"',
            'target_feature = "sse2"')):
        source.write_text(original.replace('target_os = "linux"', predicate))
        flags = ["--target", "x86_64-unknown-linux-gnu"]
        invoke(["check", app, *flags])
        output = support.evidence / f"target-doc-{index}"
        invoke(["doc", app, *flags, "-o", output])
        entries = json.loads((output / "search-index.json").read_text())
        matches = [item for item in entries
                   if item["name"].split(".")[-2:] == ["platform", "answer"]]
        assert len(matches) == 1, (predicate, output, entries)
        entry = matches[0]
        filename, separator, anchor = entry["href"].partition("#")
        assert filename and separator and anchor, (predicate, entry)
        page = (output / filename).read_text()
        article = re.search(r'<article id="' + re.escape(anchor) +
                            r'">.*?</article>', page, re.S)
        assert article, (predicate, entry, page)
        assert "<pre class=\"sig\"><code>pub fn answer(): i32</code></pre>" in article[0], (
            predicate, entry, article[0])


def driver_inline_doctests_keep_scope():
    source = packages("driver-contracts/inline-module-doctest.ny")
    original = source.read_bytes()
    for selection, count in (([], 2), (["nested"], 1)):
        events = invoke_json(["test", source, "--doc", "--format", "json",
                              *selection])
        tests = [event for event in events if event["event"] == "test"]
        assert len(tests) == count and all(e["outcome"] == "passed" for e in tests)
        assert events[-1]["passed"] == count and events[-1]["failed"] == 0
        if selection:
            assert "nested" in tests[0]["name"] and events[-1]["filtered"] == 1
        assert source.read_bytes() == original
