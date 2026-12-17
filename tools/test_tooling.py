#!/usr/bin/env python3
"""Focused behavioral checks for maintained development tooling."""

import ast
import hashlib
import importlib.util
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

import selfhost
import test_linux_target as linux
from generators import unicode_tables as unicode

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tests" / "harness"))
import alloc as alloc_runner
import modules as module_runner
import packages as package_runner
import scheduling
import source as source_runner
import std as std_runner

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tests" / "compiler" / "backend"))
import machine as machine_runner


def build_and_run(entry, directory):
    program = directory / "program"
    built = subprocess.run(
        [str(COMPILER), "build", str(entry), "-o", str(program),
         "--profile", "release", "--overflow-checks", "off",
         "--cache-dir", str(directory / "cache")],
        text=True, capture_output=True)
    if built.returncode:
        raise AssertionError(built.stdout + built.stderr)
    return subprocess.run([str(program)], capture_output=True)


class CacheEnvironmentTests(unittest.TestCase):
    def test_budget_validation_pruning_and_cli_precedence(self):
        with tempfile.TemporaryDirectory(dir=OUTPUT) as temporary:
            root = Path(temporary)
            core = root / "library/core"
            core.mkdir(parents=True)
            (core / "module.ny").write_text("pub fn value(): i32 { 42 }\n")
            source, output = root / "main.ny", root / "main"
            source.write_text("fn main(): i32 { core.value() - 42 }\n")
            output.write_bytes(b"preserve existing artifact")
            cache = root / "cache"

            def build(limit, *extra, expected=0):
                result = subprocess.run(
                    [str(COMPILER), "build", str(source),
                     "-o", str(output), "--library-dir", str(root / "library"),
                     "--explain", *extra], text=True, capture_output=True,
                    env={**os.environ, "NYLON_CACHE_DIR": str(cache),
                         "NYLON_CACHE_LIMIT_KIB": limit})
                self.assertEqual(result.returncode, expected, result.stdout + result.stderr)
                return result.stdout + result.stderr

            def cache_bytes():
                return sum(path.stat().st_size for kind in ("entries", "blobs")
                           for path in (cache / kind).rglob("*") if path.is_file())

            rejected = build("invalid", expected=2)
            self.assertIn("NYLON_CACHE_LIMIT_KIB must be a non-negative integer", rejected)
            self.assertEqual(output.read_bytes(), b"preserve existing artifact")
            self.assertIn("nylon: cache miss", build("2097152"))
            populated = cache_bytes()
            self.assertGreater(populated, 0)
            source.write_text("fn main(): i32 { core.value() - 41 }\n")
            pruned = build("1")
            self.assertIn("nylon: cache miss", pruned)
            self.assertIn("nylon: cache evicted", pruned)
            self.assertIn("over the 1024-byte budget", pruned)
            remaining = cache_bytes()
            self.assertLess(remaining, populated)
            source.write_text("fn main(): i32 { core.value() - 40 }\n")
            overridden = build("1", "--cache-limit-kib", "2097152")
            self.assertIn("nylon: cache miss", overridden)
            self.assertIn("nylon: cache stored", overridden)
            self.assertNotIn("-byte budget", overridden)
            self.assertGreater(cache_bytes(), remaining)


class SelfHostLauncherTests(unittest.TestCase):
    def test_stage2_uses_stage1_and_frozen_inputs(self):
        with tempfile.TemporaryDirectory(dir=OUTPUT) as temporary:
            root = Path(temporary)
            llvm = root / ".tools/linux-x86_64/llvm"
            tools = llvm / "bin"
            tools.mkdir(parents=True)
            pin = {"bin": "bin"}
            (llvm / ".artifact.json").write_text(json.dumps(pin))
            for name in ("clang++", "llvm-as", "ld.lld"):
                tool = tools / name
                tool.write_text("#!/bin/sh\nexit 0\n")
                tool.chmod(0o700)
            seed = root / "seed"
            seed.with_name("libnylon_runtime.a").touch()
            seed.write_text(f"""#!{sys.executable}
import os
import shutil
import sys
from pathlib import Path

arguments = sys.argv[1:]
assert "--frozen" in arguments and "--standalone" in arguments
assert Path(os.environ["NYLON_RUNTIME"]).is_file()
assert Path(os.environ["PATH"].split(os.pathsep)[0], "llvm-as").is_file()
output = Path(arguments[arguments.index("-o") + 1])
output.with_suffix(".producer").write_text(sys.argv[0])
shutil.copy2(sys.argv[0], output)
""")
            seed.chmod(0o700)
            output = root / "out"
            stage1 = output / "stage1/nylon"
            args = SimpleNamespace(seed=seed, output=output, command="stage2")
            with patch.object(selfhost, "ROOT", root), \
                    patch.object(selfhost, "artifacts", return_value={"llvm": pin}):
                with self.assertRaisesRegex(FileNotFoundError, "stage1/nylon"):
                    selfhost.run(args)
                args.command = "stage1"
                self.assertEqual(selfhost.run(args), 0)
                args.command = "stage2"
                self.assertEqual(selfhost.run(args), 0)
                args.command = "stage3"
                # The fake compiler copies itself, so stage3 reproduces stage2.
                self.assertEqual(selfhost.run(args), 0)
            self.assertEqual(stage1.with_suffix(".producer").read_text(), str(seed))
            self.assertEqual((output / "stage2/nylon.producer").read_text(), str(stage1))


class ProbeRunnerTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(dir=OUTPUT)
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.environment = {**os.environ, "XDG_CACHE_HOME": str(self.root / "cache")}
        self.environment.pop("NYLON_CACHE_DIR", None)
        for name in ("bootstrap", "native"):
            tool = self.root / name
            tool.write_text(f"""#!{sys.executable}
import os
import signal
import sys
from pathlib import Path

cache = Path(os.environ["NYLON_CACHE_DIR"])
cache.mkdir(parents=True, exist_ok=True)
owner = cache / "owner"
name = Path(sys.argv[0]).name
action = os.environ["PROBE_ACTION"]
if action == "reuse" and not owner.exists():
    sys.exit("existing cache was not reused")
if owner.exists() and owner.read_text() != name:
    sys.exit("incompatible caches were shared")
owner.write_text(name)

temporary = Path(os.environ["TMPDIR"])
if (temporary / "interrupted").exists():
    sys.exit("stale scratch was reused")
if action == "interrupt":
    (temporary / "interrupted").touch()
    os.kill(os.getppid(), signal.SIGKILL)
if action == "fail":
    sys.exit("expected probe failure")
if sys.argv[1] == "tokens":
    print('{{"tokens":[]}}')
""")
            tool.chmod(0o700)

    def run_probe(self, report, *options, action="", suite="parser"):
        runner = Path(__file__).resolve().parents[1] / "tests" / "selfhost" / "probes.py"
        mode = f"selfhost-{suite}"
        pattern = "^empty$" if suite == "lexer" else "^check-scalar-test-attribute$"
        result = subprocess.run(
            [sys.executable, str(runner), mode, str(self.root / "bootstrap"),
             str(self.root / report), "--seed", str(self.root / "native"),
             "--filter", pattern, *options],
            env={**self.environment, "PROBE_ACTION": action}, text=True, capture_output=True)
        evidence = self.root / report / mode / "evidence.json"
        return result, json.loads(evidence.read_text()) if evidence.exists() else None

    def test_lexer_compares_structured_tokens(self):
        result, evidence = self.run_probe("lexer", suite="lexer")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([case["name"] for case in evidence["cases"]], ["empty"])

    def test_repeat_reuses_cache_and_disposes_scratch(self):
        result, first = self.run_probe("first")
        self.assertEqual(result.returncode, 0, result.stderr)
        result, second = self.run_probe("second", action="reuse")
        self.assertEqual(result.returncode, 0, result.stderr)
        source = Path(second["commands"][0]["command"][2])
        self.assertEqual(str(source), first["commands"][0]["command"][2])
        self.assertFalse(source.exists())

    def test_interruption_recovery_and_failure_artifacts(self):
        result, _ = self.run_probe("interrupted", action="interrupt")
        self.assertEqual(result.returncode, -signal.SIGKILL, result.stderr)
        result, evidence = self.run_probe("failure", action="fail")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("expected probe failure", evidence["commands"][0]["stderr"])
        self.assertFalse(Path(evidence["commands"][0]["command"][2]).exists())
        result, evidence = self.run_probe("retained", "--keep-artifacts")
        self.assertEqual(result.returncode, 0, result.stderr)
        source = Path(evidence["commands"][0]["command"][2])
        self.assertEqual(source.parent, Path(evidence["artifacts"]))
        self.assertTrue(source.is_file())


class LibraryRunnerTests(unittest.TestCase):
    def test_library_workers_preserve_filtered_profile_coverage(self):
        for runner in (alloc_runner, std_runner):
            with self.subTest(runner=runner.__name__), tempfile.TemporaryDirectory(dir=OUTPUT) as temporary:
                root = Path(temporary)
                for name in ("alpha", "beta", "gamma"):
                    (root / f"{name}.ny").write_text("fn main() { 0 }\n")
                barrier = threading.Barrier(2, timeout=5)
                lock = threading.Lock()
                active = peak = 0
                seen = []

                def check(executable, source, output, profile):
                    nonlocal active, peak
                    self.assertTrue(output.is_dir())
                    with lock:
                        active += 1
                        peak = max(peak, active)
                        seen.append((source.stem, profile))
                    barrier.wait()
                    with lock:
                        active -= 1

                with patch.object(runner, "check", side_effect=check):
                    runner.main("compiler", root / "out", root,
                                ("debug", "release", "debug"), jobs=2,
                                pattern="^(alpha|gamma)$")
                self.assertEqual(peak, 2)
                self.assertCountEqual(seen, [(name, profile)
                                            for name in ("alpha", "gamma")
                                            for profile in ("debug", "release")])

    def test_library_workers_report_failures_and_reject_invalid_selection(self):
        for runner in (alloc_runner, std_runner):
            with self.subTest(runner=runner.__name__), tempfile.TemporaryDirectory(dir=OUTPUT) as temporary:
                root = Path(temporary)
                (root / "alpha.ny").write_text("fn main() { 0 }\n")
                with patch.object(runner, "check", side_effect=AssertionError("broken")):
                    with self.assertRaisesRegex(AssertionError, "alpha.ny.*debug"):
                        runner.main("compiler", root / "out", root, jobs=2)
                with self.assertRaisesRegex(ValueError, "jobs"):
                    runner.main("compiler", root / "out", root, jobs=0)
                with self.assertRaisesRegex(ValueError, "no .* cases selected"):
                    runner.main("compiler", root / "out", root, pattern="^missing$")

    def test_core_file_cases_overlap_without_running_other_cases(self):
        with tempfile.TemporaryDirectory(dir=OUTPUT) as temporary:
            root = Path(temporary)
            library = root / "library" / "core"
            library.mkdir(parents=True)
            for name in ("alpha", "beta", "gamma"):
                (library / f"{name}.ny").write_text("fn main() { 0 }\n")
            barrier = threading.Barrier(2, timeout=5)
            builds = []

            def run(arguments, **kwargs):
                if len(arguments) > 1 and arguments[1] == "build":
                    builds.append(Path(arguments[2]).parent.name)
                    barrier.wait()
                return subprocess.CompletedProcess(arguments, 0, "", "")

            with patch.object(module_runner, "__file__", str(root / "harness" / "modules.py")), \
                    patch.object(module_runner.processes, "run", side_effect=run):
                module_runner.main("compiler", root / "out", "library", jobs=2,
                                   pattern="^(alpha|gamma)$")
            self.assertCountEqual(builds, ["library-core-alpha", "library-core-gamma"])


class SchedulingTests(unittest.TestCase):
    def test_source_discovery_does_not_parse_filtered_or_unowned_files(self):
        with tempfile.TemporaryDirectory(dir=OUTPUT) as temporary:
            root = Path(temporary)
            run = root / "run"
            (run / "types").mkdir(parents=True)
            (run / "syntax").mkdir()
            wanted = run / "syntax" / "wanted.ny"
            earlier_stem = run / "types" / "alpha.ny"
            ignored = run / "types" / "ignored.ny"
            wanted.write_text("fn main(): i32 { 0 }\n")
            earlier_stem.write_text("fn main(): i32 { 0 }\n")
            ignored.write_text("// unknown: invalid\n")
            flat = run / "flat.ny"
            flat.write_text("fn main(): i32 { 0 }\n")
            helpers = run / "types" / "source_helpers"
            helpers.mkdir()
            (helpers / "module.ny").write_text("// unknown: invalid\n")
            self.assertEqual(
                [case.name for case in source_runner.load_cases(
                    "run", root, pattern="^(alpha|wanted)$")],
                ["alpha", "wanted"])
            self.assertEqual(
                [case.name for case in source_runner.load_cases("run", root, pattern="^flat$")],
                ["flat"])
            ignored.unlink()
            flat.unlink()
            earlier_stem.unlink()
            for index in range(7):
                ignored = next(f"ignored-{number}" for number in range(100)
                               if not scheduling.select(
                                   source_runner.PROFILES, lambda profile: f"ignored-{number}:{profile}",
                                   index, 7))
                path = run / "syntax" / f"{ignored}.ny"
                path.write_text("// unknown: invalid\n")
                cases = source_runner.load_cases("run", root, shard_index=index, shard_count=7)
                expected = bool(scheduling.select(
                    source_runner.PROFILES, lambda profile: f"wanted:{profile}", index, 7))
                self.assertEqual([case.name for case in cases], ["wanted"] if expected else [])
                path.unlink()

    def test_source_imported_diagnostics_keep_exact_error_contract(self):
        root = OUTPUT / "source-imported-diagnostics"
        root.mkdir(parents=True, exist_ok=True)
        source = root / "case.ny"
        source.write_text(
            "// expect-error-source: core\\num.ny\n"
            "// expect-error: constant 2840:23 panic during constant evaluation\n"
            "// expect-error-count: 1\ninvalid\n")
        case = source_runner.parse_case(source, "fail")
        for path, phase, message, accepted in (
                ("/frozen/library/core/num.ny", "constant", "panic during constant evaluation", True),
                (r"C:\frozen\library\core\num.ny", "constant", "panic during constant evaluation", True),
                ("/frozen/library/notcore/num.ny", "constant", "panic during constant evaluation", False),
                ("/frozen/library/core/num.ny", "type", "panic during constant evaluation", False),
                ("/frozen/library/core/num.ny", "constant", "different failure", False)):
            with self.subTest(path=path, phase=phase, message=message):
                result = subprocess.CompletedProcess(
                    [], 1, "", f"{path}:2840:23: error[{phase}]: {message}\n")
                runner = source_runner.Runner("compiler", case)
                with patch.object(source_runner.processes, "run", return_value=result):
                    if accepted:
                        runner.execute_fail(root)
                        self.assertEqual(len(runner.records), 1)
                    else:
                        with self.assertRaisesRegex(AssertionError, "expected error"):
                            runner.execute_fail(root)
                self.assertEqual((root / "case.out").read_bytes(), source_runner.PRESERVED)

    def test_source_receipts_track_shared_helper_changes(self):
        with tempfile.TemporaryDirectory(dir=OUTPUT) as temporary:
            root = Path(temporary)
            helpers = root / "source_helpers"
            helpers.mkdir()
            module, child = helpers / "module.ny", helpers / "poll.ny"
            module.write_text("module poll;\n")
            child.write_text("pub fn value(): i32 { 1 }\n")
            source = root / "case.ny"
            source.write_text("module source_helpers;\nfn main(): i32 { 0 }\n")

            def run(command, **kwargs):
                if command[0] == "compiler":
                    if kind == "run":
                        Path(command[command.index("-o") + 1]).write_bytes(b"program")
                    else:
                        return subprocess.CompletedProcess(
                            command, 1, "", f"{source}:2:1: error[name]: rejection\n")
                return subprocess.CompletedProcess(command, 0, "", "")

            for kind in ("run", "fail"):
                case = source_runner.Case(
                    "case", source, kind, ("debug",), [], None,
                    exits={"debug": 0}, errors=[("name", 2, 1, "rejection")])
                records = []
                with patch.object(source_runner.processes, "run", side_effect=run):
                    for changed in (None, module, child):
                        if changed:
                            changed.write_text(changed.read_text() + "// changed\n")
                        runner = source_runner.Runner("compiler", case)
                        getattr(runner, f"execute_{kind}")(root)
                        records.append(runner.records[0])
                self.assertEqual(len({record["source_sha256"] for record in records}), 1)
                self.assertNotEqual(records[0]["helper_sha256"], records[1]["helper_sha256"])
                self.assertNotEqual(records[1]["helper_sha256"], records[2]["helper_sha256"])
                self.assertEqual(records[2]["helper_sha256"],
                                 {str(path): source_runner.digest(path) for path in (module, child)})
                if kind == "run":
                    self.assertEqual(len({record["program_sha256"] for record in records}), 1)

    def test_longest_first_keeps_failed_work_and_stable_results(self):
        with tempfile.TemporaryDirectory(dir=OUTPUT) as temporary:
            root = Path(temporary)
            (root / "durations.json").write_text(
                json.dumps({"short": 1, "long": 20, "failed": 10, "bad": "invalid"}))
            seen = []

            def execute(name):
                seen.append(name)
                if name == "failed":
                    raise AssertionError
                return name

            results = scheduling.run(["short", "failed", "long"], execute, root, 1, str)
            self.assertEqual(seen, ["long", "failed", "short"])
            self.assertEqual([item for item, *_ in results], ["failed", "long", "short"])
            self.assertEqual(results[0][2], "AssertionError")
            timings = json.loads((root / "durations.json").read_text())
            self.assertEqual(set(timings), {"short", "failed", "long"})
            self.assertTrue(all(value >= 0 for value in timings.values()))
            with self.assertRaisesRegex(ValueError, "jobs"):
                scheduling.run([], execute, root, 0, str)

    def test_shards_cover_each_unit_once_independent_of_submission_order(self):
        units = [f"case-{index}:{profile}" for index in range(25)
                 for profile in ("debug", "release")]
        selected = []
        for index in range(7):
            shard = scheduling.select(units, str, index, 7)
            self.assertEqual(set(shard),
                             set(scheduling.select(reversed(units), str, index, 7)))
            selected += shard
        self.assertCountEqual(selected, units)
        for index, count in ((0, 0), (-1, 2), (2, 2)):
            with self.assertRaisesRegex(ValueError, "shard"):
                scheduling.select(units, str, index, count)

    def test_source_profiles_overlap_and_failed_diagnostics_keep_artifacts_and_evidence(self):
        with tempfile.TemporaryDirectory(dir=OUTPUT) as temporary:
            root = Path(temporary)
            compiler = root / "compiler"
            compiler.write_bytes(b"compiler")
            repeated = root / "repeated.ny"
            repeated.write_text("// profiles: debug release debug\nfn main() { 0 }\n")
            self.assertEqual(source_runner.parse_case(repeated, "run").profiles,
                             ("debug", "release"))
            cases = []
            for name in ("alpha", "beta"):
                path = root / f"{name}.ny"
                path.write_text("invalid\n")
                cases.append(source_runner.Case(
                    name, path, "fail", ("debug", "release"), [], None,
                    errors=[("name", 1, 1, "expected rejection")], count=1))
            barrier = threading.Barrier(4, timeout=5)
            history = root / "out/fail"
            history.mkdir(parents=True)
            (history / "evidence.json").write_text(json.dumps({"commands": [
                {"command": [str(compiler), "build", str(cases[1].path),
                             "--profile", "release"], "elapsed_seconds": 30},
                {"command": ["malformed", "build", "source.ny", "--profile"]}]}))

            def run(command, **kwargs):
                barrier.wait()
                path = Path(command[2])
                profile = command[command.index("--profile") + 1]
                message = ("wrong rejection" if path.stem == "beta" and profile == "release"
                           else "expected rejection")
                return subprocess.CompletedProcess(
                    command, 1, "", f"{path}:1:1: error[name]: {message}\n")

            with patch.object(source_runner, "load_cases", return_value=cases), \
                    patch.object(source_runner.processes, "run", side_effect=run), \
                    patch.object(source_runner.scheduling, "run", wraps=scheduling.run) as schedule:
                with self.assertRaisesRegex(SystemExit, "1 of 4"):
                    source_runner.run_suite("fail", compiler, root / "out", 4, None)
            self.assertEqual(schedule.call_args.kwargs["initial"], {"beta:release": 30})
            evidence = json.loads((root / "out/fail/evidence.json").read_text())
            self.assertEqual(evidence["status"], "failed")
            self.assertEqual(len(evidence["commands"]), 4)
            self.assertEqual(len(evidence["cases"]), 3)
            for profile in ("debug", "release"):
                for name in ("alpha", "beta"):
                    self.assertEqual((root / "out/fail" / profile / f"{name}.out").read_bytes(),
                                     source_runner.PRESERVED)

    def test_package_workers_isolate_resets_environments_and_failed_logs(self):
        with tempfile.TemporaryDirectory(dir=OUTPUT) as temporary:
            root = Path(temporary)
            fixtures = root / "fixtures"
            (fixtures / "path-dependency/app").mkdir(parents=True)
            compiler = root / "compiler"
            compiler.write_text("""#!/usr/bin/env python3
import os, sys, time
from pathlib import Path
owner = Path(os.environ["NYLON_CACHE_DIR"]).parent
if Path.cwd() != owner:
    sys.exit("working directory escaped case")
(owner / "owner").write_text(str(os.getppid()))
arrivals = Path(__file__).parent / "arrivals"
arrivals.mkdir(exist_ok=True)
(arrivals / owner.name).touch()
end = time.monotonic() + 5
while len(list(arrivals.iterdir())) < 2:
    if time.monotonic() > end:
        sys.exit("workers did not overlap")
    time.sleep(0.01)
if (Path(__file__).parent / "fail").exists():
    sys.exit("intentional worker failure")
lock = Path(sys.argv[2]) / "nylon.lock"
if "--locked" in sys.argv or (lock.exists() and lock.read_text() != "version: 3\\n"):
    sys.exit("nylon.lock")
lock.write_text("version: 3\\n")
""")
            compiler.chmod(0o755)
            selection = "^(missing_lock_locked|lock_corruption)$"
            output = root / "out"
            self.assertEqual(package_runner.main(
                [str(compiler), str(output), str(fixtures), selection, "-j", "2"]), 0)
            names = ("missing_lock_locked", "lock_corruption")
            self.assertEqual(len({(output / name / "owner").read_text() for name in names}), 2)
            self.assertFalse((fixtures / "path-dependency/app/nylon.lock").exists())
            self.assertFalse((output / names[0] / "path-dependency/app/nylon.lock").exists())
            self.assertEqual((output / names[1] / "path-dependency/app/nylon.lock").read_text(),
                             "version: 99\n")
            (root / "fail").touch()
            self.assertEqual(package_runner.main(
                [str(compiler), str(output), str(fixtures), selection, "-j", "2"]), 1)
            evidence = json.loads((output / "evidence.json").read_text())
            self.assertEqual(evidence["status"], "failed")
            self.assertEqual([case["name"] for case in evidence["cases"]], sorted(names))
            for name in names:
                child = json.loads((output / name / "evidence.json").read_text())
                self.assertEqual(child["status"], "failed")
                self.assertIn("intentional worker failure", child["commands"][0]["stderr"])


class MachineOracleTests(unittest.TestCase):
    def test_machine_cases_and_profiles_overlap_with_private_fixture_objects(self):
        with tempfile.TemporaryDirectory(dir=OUTPUT) as temporary:
            root = Path(temporary)
            compiler, cxx, runtime, callbacks = [root / name for name in
                                                ("nylon", "clang++", "runtime.a", "callbacks.a")]
            for path in (compiler, cxx, runtime, callbacks):
                path.write_bytes(b"fixture")
            names = ("machine-target-guarded-wide-vector-c-physical-abi",
                     "machine-target-wide-vector-aggregate-c-abi")
            barrier = threading.Barrier(4, timeout=5)
            fixtures = []
            failing = False

            def run(command, **kwargs):
                command = list(map(str, command))
                if command[0] == sys.executable:
                    try:
                        machine_runner.main(command[2:])
                    except AssertionError as error:
                        return subprocess.CompletedProcess(command, 1, "", str(error))
                elif "-o" in command:
                    output = Path(command[command.index("-o") + 1])
                    output.write_bytes(" ".join(command).encode())
                    if "-std=c11" in command:
                        fixtures.append(output)
                        barrier.wait()
                    if failing and command[0] == str(compiler) and names[0] in command[2] and \
                            command[-1] == "debug":
                        return subprocess.CompletedProcess(command, 1, "", "intentional build failure")
                return subprocess.CompletedProcess(command, 0, "", "")

            with patch.object(machine_runner, "SOURCES", dict.fromkeys(names, "fn main() { 0 }\n")), \
                    patch.object(machine_runner.processes, "run", side_effect=run):
                machine_runner.main([*map(str, (compiler, cxx, runtime, callbacks, root / "out")),
                                     "--case", names[0], "--case", names[1], "-j", "4"])
            self.assertEqual(len(set(fixtures)), 4)
            evidence = json.loads((root / "out/evidence.json").read_text())
            self.assertEqual(evidence["status"], "passed")
            self.assertEqual([(case["name"], case["profile"]) for case in evidence["cases"]],
                             [(name, profile) for name in names
                              for profile in ("debug", "release")])
            self.assertTrue(all(path.is_file() for path in fixtures))
            failing = True
            with patch.object(machine_runner, "SOURCES", dict.fromkeys(names, "fn main() { 0 }\n")), \
                    patch.object(machine_runner.processes, "run", side_effect=run):
                with self.assertRaisesRegex(AssertionError, "intentional build failure"):
                    machine_runner.main([*map(str, (compiler, cxx, runtime, callbacks, root / "out")),
                                         "--case", names[0], "--case", names[1], "-j", "4"])
            evidence = json.loads((root / "out/evidence.json").read_text())
            self.assertEqual(evidence["status"], "failed")
            self.assertEqual(len(evidence["workers"]), 4)
            self.assertEqual(len(evidence["cases"]), 3)
            self.assertTrue(any("intentional build failure" in command["stderr"]
                                for command in evidence["commands"]))

    def test_large_volatile_probe_tracks_pointer_loaded_from_cleanup_frame(self):
        body = """
  %1 = getelementptr inbounds nuw %frame, ptr %0, i32 0, i32 0
  %2 = load ptr, ptr %1, align 8
  call void @llvm.memmove.p0.p0.i64(ptr align 1 %2, ptr %source, i64 1025, i1 true)
  call void @llvm.memcpy.p0.p0.i64(ptr %destination, ptr align 1 %2, i64 1025, i1 true)
"""
        self.assertEqual(machine_runner.large_volatile_accesses("ptr %0", body), (True, True))
        self.assertEqual(machine_runner.large_volatile_accesses(
            "ptr %0", body.replace("i1 true", "i1 false")), (False, False))
        self.assertEqual(machine_runner.large_volatile_accesses(
            "ptr %0", body.replace("ptr align 1 %2", "ptr %unrelated")), (False, False))


class DebuggerTests(unittest.TestCase):
    def test_registered_sum_summaries_render_native_variants(self):
        fake_lldb = SimpleNamespace(SBError=Mock())
        fake_lldb.SBError.return_value.Success.return_value = True
        path = Path(__file__).parent / "debug" / "nylon_lldb.py"
        spec = importlib.util.spec_from_file_location("nylon_lldb", path)
        module = importlib.util.module_from_spec(spec)
        with patch.dict(sys.modules, {"lldb": fake_lldb}):
            spec.loader.exec_module(module)
        commands = []
        getattr(module, "__lldb_init_module")(SimpleNamespace(HandleCommand=commands.append), {})
        registrations = []
        for command in commands:
            parts = shlex.split(command)
            if "-x" in parts:
                registrations.append((parts[parts.index("-x") + 1],
                                      parts[parts.index("-F") + 1].rsplit(".", 1)[-1]))
        for name, labels in (
                ("Outcome<i32, ParseError>", ("success", "failure")),
                ("Outcome<(i32)?, Outcome<bool, ParseError>>", ("success", "failure")),
                ("(i32)?", ("none", "present"))):
            for tag, expected in enumerate(labels):
                with self.subTest(name=name, tag=tag):
                    callbacks = [getattr(module, callback) for regex, callback in registrations
                                 if re.search(regex, name)]
                    self.assertEqual(len(callbacks), 1)
                    value = Mock()
                    value.GetTypeName.return_value = name
                    value.GetChildMemberWithName.return_value.GetValueAsUnsigned.return_value = tag
                    self.assertEqual(callbacks[0](value, {}), expected)


class LinuxOracleTests(unittest.TestCase):
    def test_source_inputs_preserve_transitive_helpers_and_output(self):
        directory = OUTPUT / "linux-source-inputs"
        original, staged = directory / "original", directory / "staged"
        original.mkdir(parents=True, exist_ok=True)
        staged.mkdir(parents=True, exist_ok=True)
        source = original / "main.ny"
        source.write_text('module source_helpers;\nfn main(): i32 { 0 }\n')
        helpers = {
            "source_helpers/module.ny": b"module nested;\r\n",
            "source_helpers/nested/module.ny": b"pub fn answer(): i32 { 42 }\n",
        }
        for name, content in helpers.items():
            path = original / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(content)
        case = SimpleNamespace(path=source, output={"stdout": "answer=42\n",
                                                   "stderr": "diagnostic"})
        inputs = linux.stage_source_inputs(case, staged)
        self.assertEqual((staged / "source.ny").read_bytes(), source.read_bytes())
        self.assertEqual(inputs["output"], case.output)
        self.assertEqual(inputs["source_dependencies"], {
            name: hashlib.sha256(content).hexdigest() for name, content in helpers.items()})
        for name, content in helpers.items():
            self.assertEqual((staged / name).read_bytes(), content)
        nested = "source_helpers/nested/module.ny"
        (original / nested).write_bytes(b"pub fn answer(): i32 { 43 }\n")
        updated = linux.stage_source_inputs(case, staged)
        self.assertNotEqual(updated["source_dependencies"][nested],
                            inputs["source_dependencies"][nested])

    def test_source_execution_enforces_native_output_expectations(self):
        execute = next(node for node in ast.parse(linux.SOURCE_EXECUTION).body
                       if isinstance(node, ast.FunctionDef) and node.name == "execute")
        program = OUTPUT / "mock-source-program"
        program.write_bytes(b"mock linked artifact")
        case = source_runner.parse_case(
            linux.ROOT / "tests" / "source" / "run" /
            "library" / "macros" / "i13-macro-equivalents-panic-print.ny", "run")
        request = {"object": "source.o", "program": str(program), "expected": 0,
                   "output": case.output}
        for stdout, stderr, accepted in (
                ("", "diagnostic=4\n", False),
                ("plain count=3\nforwarded=5\nextra\n", "diagnostic=4\n", False),
                ("plain count=3\nforwarded=5\n", "", False),
                ("plain count=3\nforwarded=5\n",
                 "extra diagnostic\ndiagnostic=4\n", True)):
            with self.subTest(stdout=stdout, stderr=stderr):
                process = SimpleNamespace(run=Mock(side_effect=[
                    subprocess.CompletedProcess([], 0, "", ""),
                    subprocess.CompletedProcess([], 0, stdout, stderr)]))
                namespace = {"Path": Path, "os": os, "subprocess": process,
                             "hashlib": hashlib, "cxx": "clang++", "runtime": "runtime.a"}
                exec(compile(ast.Module(body=[execute], type_ignores=[]),
                             "<linux-source-execution>", "exec"), namespace)
                if accepted:
                    self.assertEqual(namespace["execute"](request)["exit_status"], 0)
                else:
                    with self.assertRaises(RuntimeError):
                        namespace["execute"](request)

    def test_unwrap_probe_requires_the_selected_panic(self):
        expectations = next(expectations for group, name, text, expectations
                            in linux.library_cases(OUTPUT) if name == "unwrap-none-aborts")
        execute = next(node for node in ast.parse(linux.LIBRARY_EXECUTION).body
                       if isinstance(node, ast.FunctionDef) and node.name == "execute")
        program = OUTPUT / "mock-library-program"
        program.write_bytes(b"mock linked artifact")
        case = {"name": "or_panic", "object": "source.o", "program": str(program),
                **expectations}
        message = b"panicked: called `or_panic` on an absent value\n"
        for status, stderr, accepted in (
                (-11, message, False), (1, message, False),
                (101, b"", False), (101, message, True)):
            with self.subTest(status=status, stderr=stderr):
                process = SimpleNamespace(run=Mock(side_effect=[
                    subprocess.CompletedProcess([], 0, "", ""),
                    subprocess.CompletedProcess([], status, b"", stderr)]))
                namespace = {"Path": Path, "os": os, "shutil": shutil,
                             "subprocess": process, "hashlib": hashlib,
                             "cxx": "clang++", "runtime": "runtime.a"}
                exec(compile(ast.Module(body=[execute], type_ignores=[]),
                             "<linux-library-execution>", "exec"), namespace)
                if accepted:
                    self.assertEqual(namespace["execute"](case)["exit_status"], 101)
                else:
                    with self.assertRaises(RuntimeError):
                        namespace["execute"](case)


class UnicodeGeneratorTests(unittest.TestCase):
    def test_selected_release_debug_categories_and_full_case_mapping(self):
        directory = OUTPUT / "unicode"
        ucd = directory / "ucd"
        (ucd / "extracted").mkdir(parents=True, exist_ok=True)
        records = []
        for scalar, category, upper, lower in (
                ("0030", "Nd", "", ""), ("0041", "Lu", "", "0061"),
                ("0061", "Ll", "0041", "")):
            fields = [scalar, "SYNTHETIC", category] + [""] * 12
            fields[12], fields[13] = upper, lower
            records.append(";".join(fields))
        files = {
            "UnicodeData.txt": "\n".join(records),
            "DerivedCoreProperties.txt": (
                "# DerivedCoreProperties-17.0.0.txt\n"
                "0041; Alphabetic\n0061; Lowercase\n0041; Uppercase\n"
                "0041; Cased\n0027; Case_Ignorable\n"
                "0300; Grapheme_Extend\n2060; Default_Ignorable_Code_Point\n"),
            "PropList.txt": "# PropList-17.0.0.txt\n0020; White_Space\n",
            "SpecialCasing.txt": "# SpecialCasing-17.0.0.txt\n0130;0069 0307;0130;0130;;\n",
            "CaseFolding.txt": "# CaseFolding-17.0.0.txt\n",
            "DerivedGeneralCategory.txt": (
                "# DerivedGeneralCategory-17.0.0.txt\n"
                "0000..001F; Cc\n200B; Cf\n0378; Cn\nE000..F8FF; Co\n"),
        }
        for name, text in files.items():
            path = ucd / "extracted" / name if name == "DerivedGeneralCategory.txt" else ucd / name
            path.write_text(text, encoding="utf-8")
        generated = unicode.render_module(unicode.read_inputs(ucd))
        (directory / "data.ny").write_text(generated, encoding="utf-8")
        entry = directory / "main.ny"
        entry.write_text("""module data
fn main(): i32 {
    if !data.is_debug_escape(0u32, false) { return 1 }
    if !data.is_debug_escape(0x200bu32, false) { return 2 }
    if !data.is_debug_escape(0x0378u32, false) { return 3 }
    if !data.is_debug_escape(0xe000u32, false) { return 4 }
    if !data.is_debug_escape(0xf8ffu32, false) { return 5 }
    if !data.is_debug_escape(0x20u32, false) { return 6 }
    if !data.is_debug_escape(0x2060u32, false) { return 7 }
    if data.is_debug_escape(0x300u32, false) { return 8 }
    if !data.is_debug_escape(0x300u32, true) { return 9 }
    if data.is_debug_escape(0x41u32, true) { return 10 }
    let lower = data.lowercase(0x130u32)
    if lower[0] != 2u32 || lower[1] != 0x69u32 || lower[2] != 0x307u32 { return 11 }
    0
}
""", encoding="utf-8")
        result = build_and_run(entry, directory)
        self.assertEqual(result.returncode, 0, result.stderr)
        (ucd / "DerivedCoreProperties.txt").write_text(
            files["DerivedCoreProperties.txt"].replace("17.0.0", "16.0.0"), encoding="utf-8")
        with self.assertRaisesRegex(ValueError, "expected a 17.0.0 UCD header"):
            unicode.read_inputs(ucd)


if __name__ == "__main__":
    COMPILER, OUTPUT = map(lambda value: Path(value).resolve(), sys.argv[1:3])
    OUTPUT.mkdir(parents=True, exist_ok=True)
    del sys.argv[1:3]
    unittest.main()
