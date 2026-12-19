"""Run with NYLON set to either compiler and its toolchain on PATH."""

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
                                stderr=subprocess.STDOUT, timeout=300)
        self.assertEqual(status, result.returncode, result.stdout)
        return result.stdout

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
        self.assertIn("declared immutable here", message)
        self.assertIn("var booked", message)
        self.source.write_text("fn f(flag: bool): i32 {\n let x: i32\n if flag { x = 1 }\n x\n}\n")
        message = self.invoke(NYLON, "check", self.source, status=1)
        self.assertIn("uninitialized", message)
        self.assertIn(":3:", message)
        self.assertNotIn("var x", message)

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
        source = "# Heading\n\n```nylon,compile_fail,error=2:immutable\nfn main() { let x = 1\n x = 2 }\n```\n"
        chapter.write_text(source)
        self.invoke(*command)
        chapter.write_text(source.replace("x = 2", "missing()"))
        self.assertIn("chapter.md:5:", self.invoke(*command, status=1))


if __name__ == "__main__":
    unittest.main()
