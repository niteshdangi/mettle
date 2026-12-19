#!/usr/bin/env python3
"""Check complete nylon examples in Markdown. See docs/book/README.md."""

import argparse
import json
from collections import Counter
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
            key, equals, value = tag.partition("=")
            if key in options:
                raise ValueError(f"{document}:{number}: duplicate tag {key}")
            if key == "run":
                if equals and value not in {"true", "false"}:
                    raise ValueError(f"{document}:{number}: invalid run permission {tag}")
                value = value or "true"
            elif key in {"snippet", "compile_fail"}:
                if equals:
                    raise ValueError(f"{document}:{number}: invalid flag {tag}")
            elif key not in {"error", "group", "file", "input"} or not value:
                raise ValueError(f"{document}:{number}: invalid tag {tag}")
            options[key] = value
        if "snippet" in options:
            if len(options) != 1:
                raise ValueError(f"{document}:{number}: snippet cannot have other tags")
            continue
        if ("compile_fail" in options) != ("error" in options):
            raise ValueError(f"{document}:{number}: compile_fail requires error=LINE:CODE")
        filename = options.get("file", "main.ny")
        for path in [filename, options.get("input", filename)]:
            if not path or path.startswith("-") or Path(path).is_absolute() or ".." in Path(path).parts:
                raise ValueError(f"{document}:{number}: invalid example path {path}")
        group = options.get("group", number)
        groups.setdefault(group, []).append(Block(number, code, filename, options))
    return groups.values()


def has_entry(compiler, target, root):
    result = subprocess.run([compiler, "syntax", str(target)], cwd=root,
                            stdout=subprocess.PIPE, text=True)
    if result.returncode:
        return False
    return any(fn["name"] == "main" and not fn.get("receiver") and fn.get("body")
               for fn in json.loads(result.stdout)["functions"])


def check(document, blocks, compiler, execute):
    with tempfile.TemporaryDirectory(prefix="nylon-book-") as directory:
        root = Path(directory).resolve()
        locations = {}
        expectations = Counter()
        permissions = set()
        inputs = set()
        for block in blocks:
            dest = root / block.filename
            dest.parent.mkdir(parents=True, exist_ok=True)
            if "run" in block.options:
                permissions.add(block.options["run"])
            if "input" in block.options:
                inputs.add(block.options["input"])
            if "error" in block.options:
                offset, _, diagnostic = block.options["error"].partition(":")
                if not offset.isdecimal() or not 1 <= int(offset) <= len(block.code):
                    raise ValueError(f"{document}:{block.line}: invalid error location")
                row = block.line + int(offset)
                if re.fullmatch(r"N[0-9]{4,}", diagnostic):
                    expectations[row, diagnostic] += 1
                else:
                    # Keep supporting exact phase and text for uncatalogued errors.
                    phase, _, reason = diagnostic.partition(":")
                    if not phase or not reason:
                        raise ValueError(f"{document}:{block.line}: expected error=LINE:CODE")
                    expectations[row, diagnostic] += 1
            mapping = locations.setdefault(dest, [])
            with dest.open("a") as output:
                output.writelines(block.code)
            mapping.extend(range(block.line + 1, block.line + len(block.code) + 1))
        if len(permissions) > 1 or (expectations and "true" in permissions):
            raise ValueError(f"{document}:{blocks[0].line}: conflicting execution permissions")
        if len(inputs) > 1:
            raise ValueError(f"{document}:{blocks[0].line}: conflicting group inputs")
        target = root / next(iter(inputs), "main.ny")
        if not target.exists():
            raise ValueError(f"{document}:{blocks[0].line}: missing input {target.name}")
        result = subprocess.run([compiler, "check", str(target)], text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        errors = Counter()

        def translate(match):
            path, row, column, detail = match.groups()
            mapping = locations.get(root / path, [])
            original = mapping[int(row) - 1] if 1 <= int(row) <= len(mapping) else None
            diagnostic = re.fullmatch(r"error\[([^]]+)\]: (.+)", detail)
            if diagnostic:
                message = diagnostic[2]
                code = re.search(r" \[(N[0-9]{4,})\]$", message)
                if code and (original, code[1]) in expectations:
                    errors[original, code[1]] += 1
                else:
                    prose = message[:code.start()] if code else message
                    errors[original, f"{diagnostic[1]}:{prose}"] += 1
            if original is None:
                return match.group()
            return f"{document}:{original}:{column}: {detail}"

        report = re.sub(r"(?m)^(.+?):(\d+):(\d+): (.*)$", translate, result.stdout)
        if expectations:
            unlocated = re.search(r"(?m)^(?:nylon: )?error\[", result.stdout)
            if result.returncode == 1 and not unlocated and errors == expectations:
                return True
            for row, expected in expectations:
                print(f"{document}:{row}: expected diagnostic {expected}", file=sys.stderr)
        elif result.returncode == 0:
            # Standalone check also accepts library files. A misspelled
            # entry must not silently turn a program into a passing library.
            if target.is_file() and not has_entry(compiler, target, root):
                print(f"{document}:{blocks[0].line}: missing fn main in {target.name}", file=sys.stderr)
                return False
            if execute and "true" in permissions:
                status = subprocess.run([compiler, "run", str(target)], cwd=root)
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
        except (OSError, ValueError) as error:
            print(error, file=sys.stderr)
            failures += 1
    print(f"{count} examples checked, {failures} failures")
    return int(failures != 0)


if __name__ == "__main__":
    sys.exit(main())
