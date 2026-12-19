"""Run with NYLON set to either compiler and its toolchain on PATH."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
NYLON = Path(shutil.which(os.environ.get("NYLON", "nylon")) or "nylon").resolve()


class Suggestions(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.work = Path(work.name)
        self.source = self.work / "sample.ny"

    def invoke(self, *args, status=0):
        result = subprocess.run(args, text=True, cwd=self.work, stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT)
        self.assertEqual(status, result.returncode, result.stdout)
        return result.stdout

    def test_diagnostic_catalog(self):
        self.invoke(sys.executable, ROOT / "tools/generators/diagnostic_codes.py", "--check")
        rows = (ROOT / "tools/generators/diagnostics.tsv").read_text().splitlines()
        numbers = [line.split("\t")[0] for line in rows]
        self.assertEqual(numbers, [f"N{i:04}" for i in range(1, len(rows) + 1)])
        samples = numbers[:14] + numbers[::97] + numbers[-1:]
        for code in samples:
            output = self.invoke(NYLON, "--explain", code)
            self.assertEqual(output.splitlines()[0], code)
            self.assertGreater(len(output.splitlines()[1]), 20)
        for invalid in ("N0000", "N00001", "N12", "N123x", f"N{len(rows) + 1:04}"):
            self.assertIn("unknown diagnostic code", self.invoke(NYLON, "--explain", invalid, status=2))
        self.assertIn("usage:", self.invoke(NYLON, "--explain", status=2))
        self.assertEqual([], list(self.work.iterdir()))

    def test_catalog_across_phases(self):
        for source, code in [
            ('fn main() { let text = "\\q" }', "N1978"),
            ("fn main(): i32 { true }", "N1432"),
            ("fn main(): bool { 7 }", "N1432"),
            ("fn main() { let a = [1, 2]; let b = a[3] }", "N0649"),
        ]:
            with self.subTest(source=source):
                self.source.write_text(source + "\n")
                message = self.invoke(NYLON, "check", self.source, status=1)
                self.assertIn(f"[{code}]", message)
                self.assertIn(code, self.invoke(NYLON, "--explain", code))

    def test_markdown_type_identity(self):
        chapter = self.work / "types.md"
        command = [sys.executable, ROOT / "tools/check_markdown.py", "--compiler", NYLON, chapter]
        chapter.write_text("```nylon,compile_fail,error=1:N1432\nfn main(): i32 { true }\n```\n")
        self.invoke(*command)
        chapter.write_text(chapter.read_text().replace("N1432", "N1978"))
        self.assertIn("expected diagnostic N1978", self.invoke(*command, status=1))

    def test_driver_operation_codes(self):
        self.source.write_text("fn main() {}\n")
        for flag, code in [("imaginary", "N2821"), ("address,address", "N1315")]:
            with self.subTest(flag=flag):
                message = self.invoke(NYLON, "build", self.source, "--sanitize", flag, status=2)
                self.assertIn(f"[{code}]", message)
        for name in ("unused", "another_name"):
            self.source.write_text("fn main() { let " + name + " = 1 }\n")
            error = self.invoke(NYLON, "lint", self.source, "--deny", "unused-binding", status=1)
            self.assertIn("error[unused-binding]", error)
            self.assertIn("[N3190]", error)

    def test_audit_rejects_silent_success(self):
        audit = [sys.executable, ROOT / "tools/check_diagnostic_codes.py", "--compiler", NYLON]
        self.source.write_text("fn main() {}\n")
        bad = self.work / "bad.ny"
        bad.write_text("fn main(): i32 { true }\n")
        self.assertIn("1 diagnostics checked", self.invoke(*audit, bad))
        self.assertIn("expected a diagnosed failure", self.invoke(*audit, self.source, bad, status=1))

    def test_audit_rejects_unrelated_errors(self):
        compiler = self.work / "fake"
        audit = [sys.executable, ROOT / "tools/check_diagnostic_codes.py", "--compiler", compiler]
        self.source.write_text("// expect-error: type 2:1 mismatch\nfn main() {}\n")
        for message in ("nylon: error[io]: cannot read a file [N0866]",
                        "other.ny:2:1: error[type]: mismatch [N0003]",
                        f"{self.source}:2:1: error[type]: different [N0003]"):
            compiler.write_text(f"#!/bin/sh\necho '{message}' >&2\nexit 1\n")
            compiler.chmod(0o755)
            self.assertIn("expected a diagnosed failure", self.invoke(*audit, self.source, status=1))

    def test_diagnostic_identity(self):
        for fn, code in [
            ("fn main() { loop { break label missing 42 } }", "N0012"),
            ("fn main(): bool { true }", "N0007"),
            ("fn main(): i32 throws i32 { 0 }", "N0008"),
            ("fn main(): i32 { missing() }", "N0009"),
            ("fn main(): i32 { unknown_variable }", "N0010"),
            ("type A { x: i32 }\nfn main(): i32 { let a = A(0); a.y }", "N0011"),
        ]:
            with self.subTest(code=code):
                self.source.write_text(fn + "\n")
                self.assertIn(f"[{code}]", self.invoke(NYLON, "check", self.source, status=1))

    def test_loan_locations(self):
        for mode, code in [("read", "N0004"), ("mut", "N0005")]:
            with self.subTest(mode=mode):
                self.source.write_text("fn main(): i32 {\n var x = Box(1)\n let y = " + mode + " x\n x = Box(2)\n y.value\n}\ntype Box { value: i32 }\n")
                message = self.invoke(NYLON, "check", self.source, status=1)
                self.assertIn(f"[{code}]", message)
                self.assertRegex(message, r"sample\.ny:3:\d+: note: conflicting borrow starts here")

    def test_static_storage(self):
        cases = [("gap18-immutable-aggregate-static-write", "N0013"),
                 ("gap18-atomic-pointer-immutable-static-relocation", "N0014")]
        for name, code in cases:
            with self.subTest(code=code):
                source = ROOT / "tests/source/fail/machine" / (name + ".ny")
                message = self.invoke(NYLON, "check", source, status=1)
                self.assertIn(f"[{code}]", message)
                self.assertNotIn("declare it with 'var", message)

    def test_missing_entry(self):
        self.source.write_text("fn helper() {}\n")
        message = self.invoke(NYLON, "build", self.source, "-o", self.work / "app", status=1)
        self.assertIn("[N0006]", message)

    def test_editor_code(self):
        self.assertIn("N0001", self.editor_codes("fn main() { let x = 1; x = 2 }"))
        self.assertIn("N1432", self.editor_codes("fn main(): i32 { true }"))

    def test_duplicate_locations(self):
        for code, source, line in [
            ("N1282", "type Pair {\n left: i32\n left: i32\n}\nfn main() {}", 2),
            ("N1306", "fn f(a: i32, a: i32) {}\nfn main() {}", 1),
        ]:
            with self.subTest(code=code):
                self.source.write_text(source + "\n")
                error = self.invoke(NYLON, "check", self.source, status=1)
                self.assertIn(f"[{code}]", error)
                self.assertRegex(error, rf"sample\.ny:{line}:\d+: note: first declaration here")
                issue = self.editor_codes(source)[code]
                location = issue["relatedInformation"][0]["location"]
                self.assertEqual(location["uri"], self.source.as_uri())
                self.assertEqual(location["range"]["start"]["line"], line - 1)

    def editor_codes(self, source):
        uri = self.source.as_uri()
        self.source.write_text(source + "\n")
        messages = [
            {"id": 1, "method": "initialize", "params": {"capabilities": {}}},
            {"method": "initialized", "params": {}},
            {"method": "textDocument/didOpen", "params": {"textDocument": {
                "uri": uri, "languageId": "nylon", "version": 1, "text": self.source.read_text()}}},
            {"id": 2, "method": "shutdown", "params": None},
            {"method": "exit", "params": None},
        ]
        packet = bytearray()
        for message in messages:
            body = json.dumps({"jsonrpc": "2.0", **message}).encode()
            packet.extend(f"Content-Length: {len(body)}\r\n\r\n".encode() + body)
        result = subprocess.run([NYLON, "lsp"], input=packet, capture_output=True, cwd=self.work)
        self.assertEqual(result.returncode, 0, result.stderr)
        replies = result.stdout
        codes = {}
        while replies:
            header, body = replies.split(b"\r\n\r\n", 1)
            length = int(header.splitlines()[0].split(b":")[1])
            reply = json.loads(body[:length])
            replies = body[length:]
            if reply.get("method") == "textDocument/publishDiagnostics" and reply["params"]["uri"] == uri:
                codes.update((issue["code"], issue) for issue in reply["params"]["diagnostics"])
        return codes

    def test_move_location(self):
        self.source.write_text("type A { x: i32 }\nfn main(): i32 {\n let a = A(0)\n let b = a\n a.x\n}\n")
        message = self.invoke(NYLON, "check", self.source, status=1)
        self.assertRegex(message, r"sample\.ny:5:\d+: error\[ownership\].*\[N0003\]")
        self.assertRegex(message, r"sample\.ny:4:\d+: note: ownership transferred here")

    def test_help(self):
        for command, example in [("run", "-- ARGS"), ("build", "-o FILE")]:
            output = self.invoke(NYLON, command, "--help")
            self.assertIn(example, output)
            self.assertIn(f"Example: nylon {command}", output)
        self.assertEqual([], list(self.work.iterdir()))

    def test_status(self):
        for signature, body, status in [("", "7", 7), (": i32", "9", 9),
                                        ("", "", 0), (": Unit", "()", 0),
                                        ("", 'io.print("Hello, world!\\n")', 0)]:
            with self.subTest(signature=signature, body=body):
                prefix = "import std.io\n" if "print" in body else ""
                self.source.write_text(f"{prefix}fn main(){signature} {{ {body} }}\n")
                output = self.invoke(NYLON, "run", self.source, status=status)
                binary = self.work / "example"
                self.invoke(NYLON, "build", self.source, "-o", binary)
                built = self.invoke(binary, status=status)
                if prefix:
                    self.assertIn("Hello, world!", output)
                    self.assertEqual("Hello, world!\n", built)

    def test_entry_errors(self):
        self.source.write_text("fn main(): bool { true }\n")
        self.assertIn("i32 or Unit", self.invoke(NYLON, "check", self.source, status=1))
        self.source.write_text('fn main(): Unit { core.panic.panic("panic from main") }\n')
        self.assertIn("panic from main", self.invoke(NYLON, "run", self.source, status=101))

    def test_binding(self):
        self.source.write_text("fn main(): i32 {\n let booked = 8\n booked += 3\n booked\n}\n")
        message = self.invoke(NYLON, "check", self.source, status=1)
        self.assertIn("[N0001]", message)
        self.assertIn("declared immutable here", message)
        self.assertIn("var booked", message)
        self.source.write_text("fn f(flag: bool): i32 {\n let x: i32\n if flag { x = 1 }\n x\n}\n")
        message = self.invoke(NYLON, "check", self.source, status=1)
        self.assertIn("[N0002]", message)
        self.assertIn("uninitialized", message)
        self.assertIn(":3:", message)
        self.assertNotIn("var x", message)

    def test_branch_note_ignores_shadowed_assignment(self):
        self.source.write_text("""fn f(flag: bool, other: bool): i32 {
    let x: i32
    if flag {
        let x: i32
        if other { x = 1 }
    }
    if other { x = 2 }
    x
}
""")
        message = self.invoke(NYLON, "check", self.source, status=1)
        self.assertIn("may be uninitialized", message)
        self.assertRegex(message, r"sample\.ny:7:\d+: note:")
        self.assertNotRegex(message, r"sample\.ny:[35]:\d+: note:")

    def test_markdown_permissions(self):
        chapter = self.work / "permissions.md"
        command = [sys.executable, ROOT / "tools/check_markdown.py", "--compiler", NYLON, chapter, "--run"]
        chapter.write_text("```nylon,run=false\nfn main() { 7 }\n```\n")
        self.invoke(*command)
        chapter.write_text("```nylon,run=maybe\nfn main() { 7 }\n```\n")
        self.assertIn("invalid run permission", self.invoke(*command, status=1))
        chapter.write_text("```nylon,group=a,run=false\nfn main() { 7 }\n```\n"
                           "```nylon,group=a,run\nfn helper() {}\n```\n")
        self.assertIn("conflicting execution permissions", self.invoke(*command, status=1))

    def test_markdown_entry_typo(self):
        chapter = self.work / "typo.md"
        command = [sys.executable, ROOT / "tools/check_markdown.py", "--compiler", NYLON, chapter]
        chapter.write_text("```nylon\n/*\nfn main() {}\n*/\nfn mian() { 7 }\n```\n")
        self.assertIn("missing fn main", self.invoke(*command, status=1))
        chapter.write_text("```nylon\nfn mian() { missing() }\n```\n")
        self.assertIn("typo.md:2:", self.invoke(*command, status=1))

    def test_markdown_wrong_reason(self):
        chapter = self.work / "failure.md"
        command = [sys.executable, ROOT / "tools/check_markdown.py", "--compiler", NYLON, chapter]
        chapter.write_text("```nylon,compile_fail,error=2:N0003\n"
                           "fn main(): i32 {\n moved_typo()\n}\n```\n")
        self.assertIn("error[name]", self.invoke(*command, status=1))
        chapter.write_text(chapter.read_text().replace("N0003", "name:moved"))
        self.assertIn("error[name]", self.invoke(*command, status=1))

    def test_markdown_rejects_extra_errors(self):
        chapter = self.work / "extra.md"
        command = [sys.executable, ROOT / "tools/check_markdown.py", "--compiler", NYLON, chapter]
        chapter.write_text("```nylon,compile_fail,error=2:name:unresolved or inaccessible function 'absent'\n"
                           "fn a() { missing() }\nfn main() { absent() }\n```\n")
        message = self.invoke(*command, status=1)
        self.assertIn("extra.md:2:", message)
        self.assertIn("extra.md:3:", message)

    def test_markdown_execution_and_groups(self):
        chapter = self.work / "run.md"
        command = [sys.executable, ROOT / "tools/check_markdown.py", "--compiler", NYLON, chapter]
        chapter.write_text("```nylon,snippet\nfn main(\n```\n"
                           "```nylon,group=app,file=helper.ny\npub fn code(): i32 { 7 }\n```\n"
                           "```nylon,group=app\nmodule helper\nfn main(): i32 { helper.code() }\n```\n")
        self.assertIn("1 examples checked", self.invoke(*command, "--run"))
        chapter.write_text(chapter.read_text().replace("group=app\n", "group=app,run\n"))
        self.invoke(*command)
        self.assertIn("exited with 7", self.invoke(*command, "--run", status=1))
        chapter.write_text("```nylon,file=../escape.ny\nfn main() {}\n```\n")
        self.assertIn("invalid example path", self.invoke(*command, status=1))

    def test_markdown(self):
        chapter = self.work / "chapter.md"
        command = [sys.executable, ROOT / "tools/check_markdown.py", "--compiler", NYLON, chapter]
        source = "# Heading\n\n```nylon,compile_fail,error=2:N0001\nfn main() { let x = 1\n x = 2 }\n```\n"
        chapter.write_text(source)
        self.invoke(*command)
        chapter.write_text(source.replace("x = 2", "missing()"))
        self.assertIn("chapter.md:5:", self.invoke(*command, status=1))


if __name__ == "__main__":
    unittest.main()
