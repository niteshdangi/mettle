"""Audit the error codes emitted by check on the source failure fixtures.

This complements tests/harness/source.py. Some fixtures only fail during a build
or under specific flags. Their success under plain check is not a failure here.
"""

import argparse
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
ERROR = re.compile(r"^(?:.*?: )?error\[\w+\]: (.*)$", re.MULTILINE)
CODE = re.compile(r" \[(N[0-9]{4,})\]$")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compiler", default="nylon")
    parser.add_argument("files", nargs="*", type=Path)
    args = parser.parse_args()
    registry = ROOT / "tools/generators/diagnostics.tsv"
    entries = {code: key for code, _, key in
               (line.split("\t") for line in registry.read_text().splitlines())}
    paths = args.files or sorted((ROOT / "tests/source/fail").rglob("*.ny"))
    failures = total = 0
    seen = set()
    for path in paths:
        if not args.files and "// expect-error:" not in path.read_text(errors="replace"):
            continue
        result = subprocess.run([args.compiler, "check", path], capture_output=True,
                                text=True, errors="replace")
        messages = ERROR.findall(result.stderr)
        if result.returncode not in (0, 1) or (result.returncode and not messages):
            print(f"{path} exited with {result.returncode} without a normal diagnostic\n"
                  f"{result.stderr}", file=sys.stderr)
            failures += 1
        for message in messages:
            total += 1
            match = CODE.search(message)
            if not match or match[1] not in entries or entries[match[1]].startswith("@"):
                failures += 1
                print(f"{path} lacks a specific registered code for {message}", file=sys.stderr)
            else:
                seen.add(match[1])
    print(f"{total} diagnostics checked, {len(seen)} distinct codes, {failures} failures")
    return int(not total or bool(failures))


if __name__ == "__main__":
    sys.exit(main())
