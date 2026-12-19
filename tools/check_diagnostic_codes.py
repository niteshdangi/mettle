"""Audit error codes on failure fixtures, including profile and target variants."""

import argparse
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests/harness"))
import directives

ERROR = re.compile(r"^(?:.*?: )?error\[[\w-]+\](?:: | [0-9]+:[0-9]+ )(.*)$", re.MULTILINE)
CODE = re.compile(r" \[(N[0-9]{4,})\]$")


def cases(files):
    if files:
        for path in files:
            yield path, []
        return
    for path in sorted((ROOT / "tests/source/fail").rglob("*.ny")):
        options, _ = directives.parse(path.read_text(errors="replace"))
        if "expect-error" not in options:
            continue
        flags = shlex.split(options.get("flags", [""])[0])
        if "arch" in options:
            flags.extend(["--target", options["arch"][0] + "-unknown-linux-gnu"])
        for profile in options.get("profiles", ["debug"])[0].split():
            yield path, [*flags, "--profile", profile]


def invoke(compiler, path, flags, build):
    def run(*args):
        return subprocess.run([compiler, *args, *flags], capture_output=True,
                              text=True, errors="replace")

    result = run("check", path)
    # Check permits library inputs. For example, a missing executable entry
    # point is only diagnosed by build. Never run the generated program.
    if build and result.returncode == 0:
        with tempfile.TemporaryDirectory() as directory:
            result = run("build", path, "-o", Path(directory) / "audited")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compiler", default="nylon")
    parser.add_argument("files", nargs="*", type=Path)
    args = parser.parse_args()
    registry = ROOT / "tools/generators/diagnostics.tsv"
    entries = {code: key for code, _, key in
               (line.split("\t") for line in registry.read_text().splitlines())}
    missing = invalid = total = inputs = 0
    seen = set()
    for path, flags in cases(args.files):
        inputs += 1
        result = invoke(args.compiler, path, flags, not args.files)
        messages = ERROR.findall(result.stderr)
        label = " ".join([str(path), *flags])
        if result.returncode != 1 or not messages:
            print(f"{label} exited with {result.returncode}, expected a diagnosed failure\n"
                  f"{result.stderr}", file=sys.stderr)
            missing += 1
        for message in messages:
            total += 1
            match = CODE.search(message)
            if not match or match[1] not in entries or entries[match[1]].startswith("@"):
                invalid += 1
                print(f"{label} lacks a specific registered code for {message}", file=sys.stderr)
            else:
                seen.add(match[1])
    print(f"{inputs - missing}/{inputs} inputs rejected, {total} diagnostics checked, "
          f"{len(seen)} distinct codes, {invalid} missing or category-only codes")
    return int(not total or bool(missing or invalid))


if __name__ == "__main__":
    sys.exit(main())
