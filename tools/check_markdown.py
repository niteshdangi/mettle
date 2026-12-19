#!/usr/bin/env python3
"""Check complete nylon examples in Markdown. See docs/book/README.md."""

import argparse
from dataclasses import dataclass
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile


@dataclass
class Block:
    line: int
    code: list[str]
    filename: str
    options: dict[str, str]


def examples(document):
    lines = iter(enumerate(document.read_text().splitlines(keepends=True), 1))
    groups = {}
    for number, line in lines:
        opening = re.fullmatch(r" {0,3}(`{3,}|~{3,})(.*)", line.rstrip("\n"))
        if not opening:
            continue
        fence, info = opening.groups()
        closing = re.compile(r" {0,3}" + fence[0] + "{%d,}" % len(fence) + r"\s*")
        code = []
        for _, body in lines:
            if closing.fullmatch(body):
                break
            code.append(body)
        else:
            raise ValueError(f"{document}:{number}: unclosed fence")
        language, *tags = info.strip().split(",")
        if language != "nylon":
            continue
        options = {}
        for tag in tags:
            key, _, value = tag.partition("=")
            if key not in {"snippet", "compile_fail", "error", "group", "file", "input", "run"} or key in options:
                raise ValueError(f"{document}:{number}: invalid tag {tag}")
            options[key] = value
        if "snippet" in options:
            continue
        if not options and not re.search(r"(?m)^\s*(?:pub\s+)?fn\s+main\s*\(", "".join(code)):
            continue
        if ("compile_fail" in options) != ("error" in options):
            raise ValueError(f"{document}:{number}: compile_fail requires error=LINE:MESSAGE")
        filename = options.get("file", "main.ny")
        for path in [filename, options.get("input", filename)]:
            if not path or path.startswith("-") or Path(path).is_absolute() or ".." in Path(path).parts:
                raise ValueError(f"{document}:{number}: invalid example path {path}")
        group = options.get("group", number)
        groups.setdefault(group, []).append(Block(number, code, filename, options))
    return groups.values()


def check(document, blocks, compiler, execute):
    with tempfile.TemporaryDirectory(prefix="nylon-book-") as directory:
        root = Path(directory).resolve()
        locations = {}
        expectations = []
        inputs = set()
        for block in blocks:
            dest = root / block.filename
            dest.parent.mkdir(parents=True, exist_ok=True)
            if "input" in block.options:
                inputs.add(block.options["input"])
            if "error" in block.options:
                offset, _, reason = block.options["error"].partition(":")
                if not reason or not offset.isdecimal() or not 1 <= int(offset) <= len(block.code):
                    raise ValueError(f"{document}:{block.line}: invalid error location or message")
                expectations.append((block.line + int(offset), reason))
            mapping = locations.setdefault(dest, [])
            with dest.open("a") as output:
                output.writelines(block.code)
            mapping.extend(range(block.line + 1, block.line + len(block.code) + 1))
        if len(inputs) > 1:
            raise ValueError(f"{document}:{blocks[0].line}: conflicting group inputs")
        target = root / next(iter(inputs), "main.ny")
        if not target.exists():
            raise ValueError(f"{document}:{blocks[0].line}: missing input {target.name}")
        result = subprocess.run([compiler, "check", str(target)], text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=300)
        errors = []

        def translate(match):
            path, row, column, detail = match.groups()
            mapping = locations.get(root / path, [])
            if not 1 <= int(row) <= len(mapping):
                return match.group()
            original = mapping[int(row) - 1]
            if detail.startswith("error["):
                errors.append((original, detail))
            return f"{document}:{original}:{column}: {detail}"

        report = re.sub(r"(?m)^(.+?):(\d+):(\d+): (.*)$", translate, result.stdout)
        if expectations:
            if result.returncode == 1 and all(any(row == found and reason in message
                                                  for found, message in errors)
                                              for row, reason in expectations):
                return True
            print(f"{document}:{blocks[0].line}: expected errors {expectations}", file=sys.stderr)
        elif result.returncode == 0:
            if execute and any("run" in b.options for b in blocks):
                status = subprocess.run([compiler, "run", str(target)], cwd=root, timeout=300)
                if status.returncode:
                    print(f"{document}:{blocks[0].line}: exited with {status.returncode}", file=sys.stderr)
                    return False
            return True
        print(report, file=sys.stderr)
        return False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("markdown", nargs="+", type=Path)
    parser.add_argument("--compiler", default="nylon")
    parser.add_argument("--run", action="store_true", help="execute only examples explicitly marked run")
    args = parser.parse_args()
    compiler = shutil.which(args.compiler)
    if not compiler:
        parser.error(f"compiler not found: {args.compiler}")
    count = failures = 0
    for document in args.markdown:
        try:
            for blocks in examples(document):
                count += 1
                if not check(document, blocks, Path(compiler).resolve(), args.run):
                    failures += 1
        except (OSError, ValueError, subprocess.TimeoutExpired) as error:
            print(error, file=sys.stderr)
            failures += 1
    print(f"{count} examples checked, {failures} failures")
    return int(failures != 0)


if __name__ == "__main__":
    sys.exit(main())
