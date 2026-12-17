#!/usr/bin/env python3
"""Runs the self-host lexer, parser, and Unicode parity probes."""

import argparse
import importlib
import sys
from pathlib import Path

TESTS = Path(__file__).resolve().parents[1]


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("selfhost-lexer", "selfhost-parser",
                                         "selfhost-unicode"))
    parser.add_argument("executable")
    parser.add_argument("directory")
    parser.add_argument("--seed", help="compiled nylon seed")
    parser.add_argument("--filter", help="only selected lexer/parser cases")
    parser.add_argument("--ucd-dir", help="pinned Unicode 16.0.0 UCD directory")
    parser.add_argument("--keep-artifacts", action="store_true")
    args = parser.parse_args(argv)
    if args.mode.startswith("selfhost-") and not args.seed:
        parser.error(args.mode + " requires --seed")
    if args.filter and args.mode not in {"selfhost-parser", "selfhost-lexer"}:
        parser.error("--filter requires selfhost-parser or selfhost-lexer")
    if args.mode == "selfhost-unicode" and not args.ucd_dir:
        parser.error("selfhost-unicode requires --ucd-dir")
    sys.path.insert(0, str(TESTS / "harness"))
    importlib.import_module("probes").run_suite(
        args.mode, args.executable, args.directory, args.seed, args.filter,
        args.ucd_dir, args.keep_artifacts)


if __name__ == "__main__":
    main()
