import json
import os
import shutil
import time
from pathlib import Path

import processes

mettle: Path
evidence: Path
fixtures: Path
COMMANDS = []


def reset():
    shutil.rmtree(evidence, ignore_errors=True)
    shutil.copytree(fixtures, evidence)


def invoke_result(arguments, env=None):
    environment = {**os.environ, "METTLE_CACHE_DIR": str(evidence / "cache")}
    if env:
        environment.update(env)
    command = [str(mettle), *map(str, arguments)]
    begin = time.perf_counter()
    result = processes.run(command, text=True, capture_output=True, env=environment)
    COMMANDS.append({"command": command, "exit_status": result.returncode,
                     "elapsed_seconds": time.perf_counter() - begin,
                     "stdout": result.stdout, "stderr": result.stderr})
    return result


def invoke(arguments, expected=0, contains=()):
    result = invoke_result(arguments)
    text = result.stdout + result.stderr
    if result.returncode != expected:
        raise AssertionError(f"{arguments}: expected {expected}, got "
                             f"{result.returncode}\n{text}")
    for needle in ([contains] if isinstance(contains, str) else contains):
        if needle not in text:
            raise AssertionError(f"{arguments}: missing {needle!r}\n{text}")
    return text


def invoke_json(arguments, expected=0):
    result = invoke_result(arguments)
    if result.returncode != expected:
        raise AssertionError(f"{arguments}: expected {expected}, got "
                             f"{result.returncode}\n"
                             f"{result.stdout}{result.stderr}")
    if result.stderr:
        raise AssertionError(f"{arguments}: unexpected stderr\n{result.stderr}")
    return [json.loads(line) for line in result.stdout.splitlines()]


def build_and_run(directory, *extra):
    output = evidence / "out.bin"
    output.unlink(missing_ok=True)
    invoke(["build", directory, "-o", output, *extra])
    result = processes.run([str(output)])
    assert result.returncode == 0, f"{directory}: program exited {result.returncode}"


def explained(directory, *extra, expected=0, contains=()):
    """Builds with the cache log; returns (log, output path)."""
    output = evidence / "out.bin"
    output.unlink(missing_ok=True)
    text = invoke(["build", directory, "-o", output, "--explain", *extra],
                  expected, contains)
    return text, output


def exit_code(program):
    return processes.run([str(program)]).returncode


def edit(path, old, new):
    text = path.read_text()
    assert old in text, (path, old)
    path.write_text(text.replace(old, new))


def packages(name):
    return evidence / name


def lock_of(directory):
    return (directory / "lock.mettle").read_text()
