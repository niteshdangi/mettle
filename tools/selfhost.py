"""Build and test individual stages of the Mettle compiler on Linux x86-64."""

import argparse
import filecmp
import json
import os
import subprocess
import sys
from pathlib import Path

from bootstrap import ROOT, artifacts, host_platform


def executable(path):
    if not path.is_file() or not os.access(path, os.X_OK):
        raise FileNotFoundError(f"expected an executable at {path}")
    return path


def run(args):
    host = host_platform()
    if host != "linux-x86_64":
        raise RuntimeError("self-hosting requires a Linux x86-64 host")
    seed = executable(args.seed.resolve())
    runtime = seed.with_name("libmettle_runtime.a")
    if not runtime.is_file():
        raise FileNotFoundError(f"expected the seed runtime archive at {runtime}")
    llvm = artifacts(host)["llvm"]
    prefix = ROOT / ".tools" / host / "llvm"
    marker = prefix / ".artifact.json"
    if not marker.is_file() or json.loads(marker.read_text()) != llvm:
        raise RuntimeError("missing or unrecognized pinned LLVM; run python3 tools/bootstrap.py")
    bin_dir = prefix / llvm["bin"]
    clang = executable(bin_dir / "clang++")
    linker = executable(bin_dir / "ld.lld")
    executable(bin_dir / "llvm-as")

    output = args.output.resolve()
    stage1 = output / "stage1" / "mettle"
    environment = {**os.environ,
                   "PATH": os.pathsep.join((str(bin_dir), os.environ.get("PATH", os.defpath))),
                   "METTLE_RUNTIME": str(runtime),
                   "METTLE_CACHE_DIR": str(output / "seed-cache")}
    def invoke(command):
        status = subprocess.run(command, cwd=ROOT, env=environment).returncode
        return status if status >= 0 else 128 - status

    def build(compiler, package, destination):
        probe = subprocess.run([linker, "--version"], env=environment, text=True,
                               capture_output=True)
        if probe.returncode:
            raise RuntimeError(f"cannot run pinned linker {linker}: {probe.stderr.strip()}")
        destination.parent.mkdir(parents=True, exist_ok=True)
        return invoke([compiler, "build", package, "--frozen", "--standalone",
                       "--target", "x86_64-unknown-linux-gnu", "--profile", "debug",
                       "--library-dir", ROOT / "library", "--cc", clang, "-o", destination])

    driver = ROOT / "compiler" / "driver"
    if args.command == "stage1":
        return build(seed, driver, stage1)
    if args.command == "stage2":
        return build(executable(stage1), driver, output / "stage2" / "mettle")
    if args.command == "stage3":
        stage2 = executable(output / "stage2" / "mettle")
        stage3 = output / "stage3" / "mettle"
        if status := build(stage2, driver, stage3):
            return status
        if not filecmp.cmp(stage2, stage3, shallow=False):
            raise RuntimeError(f"stage2 and stage3 differ: {stage2} {stage3}")
        print("selfhost: stage2 and stage3 are identical")
        return 0

    probes = ROOT / "tests" / "selfhost"
    report = output / "parity"
    if args.suite == "unicode":
        native = report / "mettle-unicode"
        if status := build(seed, probes / "unicode", native):
            return status
    else:
        native = executable(stage1)
    command = [sys.executable, probes / "probes.py", f"selfhost-{args.suite}",
               seed, report, "--seed", native]
    if args.filter is not None:
        command.extend(("--filter", args.filter))
    if args.ucd_dir is not None:
        command.extend(("--ucd-dir", args.ucd_dir.resolve()))
    return invoke(command)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    build = ROOT / "build" / "linux-x86_64"
    parser.add_argument("--seed", type=Path, default=build / "Debug" / "mettle",
                        help="C++ seed executable beside libmettle_runtime.a")
    parser.add_argument("--output", type=Path, default=build / "selfhost",
                        help="directory for stage executables, parity evidence, and caches")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("stage1", help="build the Mettle compiler with the C++ seed")
    commands.add_parser("stage2", help="build the Mettle compiler with an existing stage1")
    commands.add_parser("stage3", help="rebuild with an existing stage2 and require identical bytes")
    parity = commands.add_parser("parity", help="run a native lexer, parser, or Unicode suite")
    parity.add_argument("suite", choices=("lexer", "parser", "unicode"))
    parity.add_argument("--filter", help="select lexer/parser cases by regex")
    parity.add_argument("--ucd-dir", type=Path, help="pinned Unicode 16.0.0 inputs")
    args = parser.parse_args()
    if args.command == "parity":
        if args.suite == "unicode" and (args.ucd_dir is None or args.filter is not None):
            parity.error("unicode requires --ucd-dir and does not accept --filter")
        if args.suite != "unicode" and args.ucd_dir is not None:
            parity.error("--ucd-dir is only used by unicode")
    try:
        return run(args)
    except (OSError, RuntimeError, json.JSONDecodeError) as error:
        parser.exit(1, f"selfhost: {error}\n")


if __name__ == "__main__":
    sys.exit(main())
