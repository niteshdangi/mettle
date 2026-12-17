#!/usr/bin/env python3
"""Runs the one-file-per-case compiler programs in tests/source.

  source.py run  COMPILER OUTDIR [-j N] [--filter REGEX]   tests/source/run/<feature>/*.ny
  source.py fail COMPILER OUTDIR [-j N] [--filter REGEX]   tests/source/fail/<feature>/*.ny

Every case is a standalone program whose leading `// key: value` comment lines
(see directives.py) configure it. The lines stay in the file, so diagnostic
line numbers count them. The case name is the file name without `.ny`.
Cases may declare `module source_helpers;` to reuse the adjacent helper module;
receipts hash its module.ny and all .ny files beneath that directory.

run cases are built and executed once per profile:
  expect-exit          exit status of the program, or `trap` for an abort (default 0)
  expect-exit-debug    overrides expect-exit under the debug profile
  expect-exit-release  overrides expect-exit under the release profile
  expect-stdout        exact stdout as a JSON string (including escaped newlines)
  expect-stderr        required stderr substring as a JSON string
  profiles             space-separated subset of `debug release` (default both)
  flags                extra `nylon build` arguments
  arch                 `aarch64` or `x86_64`: skipped on any other host
  truncated            reason: the file deliberately lacks its final newline because the
                       program ends mid-construct (the only way to omit it)

fail cases must be rejected with exit status 1, leave a pre-existing output
file untouched, and report every expected diagnostic:
  expect-error         `PHASE LINE:COL MESSAGE`; one diagnostic must carry all three
  expect-error-source  optional relative imported path (for example core/num.ny);
                       matches a complete path suffix, with either slash style
  expect-error-count   exact number of diagnostics (optional)
  expect-note/help     expected related diagnostic text (optional)
  profiles, flags, arch as above (default profile: debug)
"""

import argparse
import hashlib
import json
import os
import platform
import re
import resource
import shlex
import signal
import sys
import time
from dataclasses import dataclass, field, replace
from pathlib import Path

import directives
import processes
import scheduling

ROOT = Path(__file__).resolve().parents[1] / "source"
PROFILES = ("debug", "release")
SUPPORT_DIRECTORIES = {"macro_cross_module_qualified", "macro_private_cross_module",
                       "source_helpers"}
COMMON_KEYS = {"profiles", "flags", "arch", "truncated"}
KEYS = {"run": COMMON_KEYS | {"expect-exit", "expect-exit-debug", "expect-exit-release",
                              "expect-stdout", "expect-stderr"},
        "fail": COMMON_KEYS | {"expect-error", "expect-error-count", "expect-error-source",
                               "expect-note", "expect-help"}}
ERROR = re.compile(r"(\w+) (\d+):(\d+) (.+)")
PRESERVED = b"preserve existing artifact"


@dataclass
class Case:
    name: str
    path: Path
    kind: str
    profiles: tuple
    flags: list
    arch: object
    exits: dict = field(default_factory=dict)
    errors: list = field(default_factory=list)
    related: list = field(default_factory=list)
    count: object = None
    header_lines: int = 0
    error_source: object = None
    output: dict = field(default_factory=dict)


def host_arch():
    machine = platform.machine().lower()
    return {"arm64": "aarch64", "amd64": "x86_64"}.get(machine, machine)


def single(options, key, default, name):
    values = options.get(key)
    if values is None:
        return default
    if len(values) != 1:
        raise ValueError(f"{name}: directive `{key}` must appear once")
    return values[0]


def parse_exit(value, name):
    if value == "trap":
        return value
    try:
        return int(value)
    except ValueError:
        raise ValueError(f"{name}: expect-exit must be an integer or `trap`, not {value!r}") from None


def parse_case(path, kind):
    name = path.stem
    text = path.read_text()
    options, header_lines = directives.parse(text)
    unknown = set(options) - KEYS[kind]
    if unknown:
        raise ValueError(f"{name}: unknown {kind} directive(s) {sorted(unknown)}")
    profiles = tuple(dict.fromkeys(single(
        options, "profiles", "debug release" if kind == "run" else "debug", name).split()))
    if not profiles or not set(profiles) <= set(PROFILES):
        raise ValueError(f"{name}: profiles must be a non-empty subset of {PROFILES}")
    if ("truncated" in options) == text.endswith("\n"):
        raise ValueError(f"{name}: a `truncated` directive and a missing final newline "
                         "must go together")
    case = Case(name, path, kind, profiles, shlex.split(single(options, "flags", "", name)),
                single(options, "arch", None, name),
                header_lines=header_lines)
    if kind == "run":
        for stream in ("stdout", "stderr"):
            value = single(options, f"expect-{stream}", None, name)
            if value is not None:
                try:
                    expected = json.loads(value)
                except json.JSONDecodeError as error:
                    raise ValueError(f"{name}: expect-{stream} requires a JSON string") from error
                if not isinstance(expected, str):
                    raise ValueError(f"{name}: expect-{stream} requires a JSON string")
                case.output[stream] = expected
        default = parse_exit(single(options, "expect-exit", "0", name), name)
        for profile in PROFILES:
            case.exits[profile] = parse_exit(
                single(options, f"expect-exit-{profile}", str(default), name), name)
    else:
        source = single(options, "expect-error-source", None, name)
        if source is not None:
            source = source.replace("\\", "/")
            if ":" in source or any(part in ("", ".", "..") for part in source.split("/")):
                raise ValueError(f"{name}: expect-error-source must be a relative file path")
            case.error_source = source
        if "expect-error" not in options:
            raise ValueError(f"{name}: fail case requires an expect-error directive")
        for entry in options["expect-error"]:
            match = ERROR.fullmatch(entry)
            if not match:
                raise ValueError(f"{name}: expect-error must be `PHASE LINE:COL MESSAGE`, "
                                 f"not {entry!r}")
            case.errors.append((match[1], int(match[2]), int(match[3]), match[4]))
        for kind in ("note", "help"):
            for entry in options.get(f"expect-{kind}", []):
                case.related.append((kind, entry))
        if "expect-error-count" in options:
            case.count = int(single(options, "expect-error-count", None, name))
    return case


def load_cases(kind, root=ROOT, arch=None, pattern=None, shard_index=0, shard_count=1):
    """Filters paths before parsing cases for the requested architecture and possible shard profiles."""
    arch = arch or host_arch()
    source_root = Path(root) / kind
    paths = [
        path for path in source_root.rglob("*.ny")
        if not SUPPORT_DIRECTORIES.intersection(path.relative_to(source_root).parts[:-1])
    ]
    paths.sort(key=lambda path: path.stem)
    if pattern:
        selected = re.compile(pattern)
        paths = [path for path in paths if selected.search(path.stem)]
    if shard_count != 1 or shard_index:
        paths = sorted(
            {path for path, _ in scheduling.select(
                [(path, profile) for path in paths for profile in PROFILES],
                lambda item: f"{item[0].stem}:{item[1]}", shard_index, shard_count)},
            key=lambda path: path.stem)
    cases = [parse_case(path, kind) for path in paths]
    return [case for case in cases if case.arch in (None, arch)]


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def source_receipt(path):
    helpers = {}
    if re.search(r"^module source_helpers;\s*$", path.read_text(), re.MULTILINE):
        directory = path.parent / "source_helpers"
        inputs = {directory / "module.ny", *directory.rglob("*.ny")}
        helpers = {str(helper): digest(helper) for helper in sorted(inputs)}
    return {"source_sha256": digest(path), "helper_sha256": helpers}


class Runner:
    def __init__(self, executable, case):
        self.executable = executable
        self.case = case
        self.commands = []
        self.records = []

    def run(self, arguments, expected=0):
        begin = time.perf_counter()
        result = processes.run(arguments, text=True, capture_output=True)
        self.commands.append({"command": list(map(str, arguments)),
                              "exit_status": result.returncode,
                              "elapsed_seconds": time.perf_counter() - begin,
                              "stdout": result.stdout, "stderr": result.stderr})
        if (expected == "trap" and result.returncode != -signal.SIGABRT) or (
                expected != "trap" and result.returncode != expected):
            raise AssertionError(f"{self.case.name}: {arguments!r}: expected {expected}, got "
                                 f"{result.returncode}\n{result.stdout}{result.stderr}")
        return result

    def execute_run(self, directory):
        case = self.case
        for profile in case.profiles:
            program = directory / f"{case.name}-{profile}"
            inputs = source_receipt(case.path)
            self.run([self.executable, "build", case.path, "-o", program,
                      "--profile", profile, "--standalone", *case.flags])
            result = self.run([program], case.exits[profile])
            for stream, expected in case.output.items():
                actual = getattr(result, stream)
                matches = actual == expected if stream == "stdout" else expected in actual
                if not matches:
                    raise AssertionError(f"{case.name}: expected {stream} {expected!r}, "
                                         f"got {actual!r}")
            self.records.append({"file": str(case.path), **inputs,
                                 "profile": profile, "expected": case.exits[profile],
                                 "program_sha256": digest(program)})

    def execute_fail(self, directory):
        case = self.case
        program = directory / f"{case.name}.out"
        program.write_bytes(PRESERVED)
        for profile in case.profiles:
            inputs = source_receipt(case.path)
            result = self.run([self.executable, "build", case.path, "-o", program,
                               "--profile", profile, "--standalone", *case.flags], 1)
            if program.read_bytes() != PRESERVED:
                raise AssertionError(f"{case.name}: failed compilation damaged existing output")
            for phase, line, column, message in case.errors:
                if not directives.matches_error(
                        case.path, (phase, line, column, message), result.stderr,
                        source_suffix=case.error_source):
                    raise AssertionError(f"{case.name}: expected error[{phase}] containing "
                                         f"{message!r} at {line}:{column}:\n{result.stderr}")
            for kind, message in case.related:
                if f"{kind}: {message}" not in result.stderr:
                    raise AssertionError(f"{case.name}: expected {kind} containing "
                                         f"{message!r}:\n{result.stderr}")
            if case.count is not None and len(re.findall(r": error\[", result.stderr)) != case.count:
                raise AssertionError(f"{case.name}: expected exactly {case.count} "
                                     f"diagnostic(s):\n{result.stderr}")
            self.records.append({"file": str(case.path), "phase": case.errors[0][0],
                                 "profile": profile, **inputs})


def run_suite(kind, executable, output, jobs, pattern, shard_index=0, shard_count=1):
    executable = str(Path(executable).resolve())
    directory = Path(output).resolve() / kind
    if shard_count > 1:
        directory /= f"shard-{shard_index}"
    directory.mkdir(parents=True, exist_ok=True)
    cases = load_cases(kind, pattern=pattern, shard_index=shard_index, shard_count=shard_count)
    if not cases:
        raise SystemExit(f"no {kind} cases selected")
    cases = scheduling.select(
        [replace(case, profiles=(profile,)) for case in cases for profile in case.profiles],
        lambda case: f"{case.name}:{case.profiles[0]}", shard_index, shard_count)
    evidence = {"scope": "Source regressions through the initial I06 machine boundary; "
                         "not full language or release qualification",
                "status": "in_progress", "mode": kind, "compiler_sha256": digest(executable),
                "host": platform.platform(), "jobs": jobs, "commands": [], "cases": []}
    begin = time.perf_counter()

    def execute(case):
        runner = Runner(executable, case)
        target = directory / case.profiles[0]
        target.mkdir(exist_ok=True)
        try:
            getattr(runner, f"execute_{kind}")(target)
        except Exception as error:  # noqa: BLE001
            return runner, str(error) or type(error).__name__
        return runner, None

    failures = []
    initial = {}
    try:
        previous = json.loads((Path(output) / kind / "evidence.json").read_text())
    except (OSError, ValueError):
        previous = {}
    if isinstance(previous, dict) and isinstance(previous.get("commands"), list):
        for record in previous["commands"]:
            command = record.get("command", []) if isinstance(record, dict) else []
            if not isinstance(command, list) or not all(isinstance(arg, str) for arg in command):
                continue
            if len(command) > 2 and command[1] == "build" and "--profile" in command[:-1]:
                profile = command[command.index("--profile") + 1]
                initial[f"{Path(command[2]).stem}:{profile}"] = record.get("elapsed_seconds", 0)
    for _, result, scheduling_error, _ in scheduling.run(
            cases, execute, directory, jobs,
            lambda case: f"{case.name}:{case.profiles[0]}", initial=initial):
        if scheduling_error:
            failures.append(scheduling_error)
            continue
        runner, error = result
        evidence["commands"] += runner.commands
        evidence["cases"] += runner.records
        if error:
            failures.append(error)
    elapsed = time.perf_counter() - begin
    evidence["status"] = "failed" if failures else "passed"
    evidence["elapsed_seconds"] = elapsed
    evidence["child_peak_rss_high_water"] = resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss
    evidence["rss_units"] = "bytes" if platform.system() == "Darwin" else "KiB"
    evidence["rss_scope"] = "cumulative child high-water mark, not isolated per-command memory"
    (directory / "evidence.json").write_text(json.dumps(evidence, indent=2) + "\n")
    if failures:
        print("\n\n".join(failures), file=sys.stderr)
        raise SystemExit(f"{kind}: {len(failures)} of {len(cases)} source/profile unit(s) failed")
    print(f"{kind}: passed {len(cases)} source/profile units, {len(evidence['cases'])} retained executions, "
          f"{len(evidence['commands'])} commands in {elapsed:.1f}s with {jobs} jobs")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("kind", choices=("run", "fail"))
    parser.add_argument("executable")
    parser.add_argument("output")
    scheduling.arguments(parser, os.cpu_count() or 1)
    parser.add_argument("--filter", help="only cases whose name matches this regular expression")
    arguments = parser.parse_args()
    run_suite(arguments.kind, arguments.executable, arguments.output, max(arguments.jobs, 1),
              arguments.filter, arguments.shard_index, arguments.shard_count)
