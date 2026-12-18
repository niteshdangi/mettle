#!/usr/bin/env python3
"""Package, CLI, editor, and offline integration regressions.

Usage: packages.py NylonExecutable EvidenceDir FixturesDir [REGEX] [-j N]
"""

import argparse
import hashlib
import json
import os
import re
import select
import shutil
import struct
import subprocess
import sys
import time
from pathlib import Path

import package_support as support
import processes
import scheduling
from package_support import (build_and_run, edit, exit_code, explained, invoke,
                             invoke_json, invoke_result, lock_of, packages, reset)

from driver_cases import (
    check_report_gaps_continues_through_borrow_failures,
    fmt_normalizes_layout_only,
    lint_reports_semantic_findings,
    lint_reports_implicit_argument_access,
    run_forwards_args_and_exit_status,
    test_reports_pass_fail_ignored_and_isolates_panics,
    test_filter_exact,
    harness_quoted_names,
    bench_reports_timing,
    find_dwarfdump,
    debug_info,
    find_lldb,
    debugger_workflow,
    doc_writes_deterministic_html,
    doc_resolves_dependency_links_and_warns,
    doc_standalone_warning_sources,
    doctests_run_isolated_examples,
    test_json_timeout_and_modules,
    driver_output_preserves_imports,
    driver_panic_rejects_other_signals,
    driver_compile_fail_requires_checking,
    driver_feature_backtracks,
    driver_git_host_outputs_preserve_package_paths,
    driver_host_scripts_consume_generated_context,
    host_dependency_script_uses_host_target,
    host_tool_contexts_keep_target_outputs_separate,
    host_script_link_libraries_invalidate_executable_cache,
    driver_docs_preserve_target_cfg,
    driver_inline_doctests_keep_scope,
)
from editor_cases import (
    LanguageClient,
    language_server_imported_diagnostics,
    language_server,
    lsp_position,
    lsp_word_ranges,
    checked_rename,
    driver_rename_preserves_bindings,
    driver_conditional_pattern_rename,
    driver_qualified_cross_file_rename,
    driver_checked_methods_disambiguate,
    driver_generic_parameter_labels,
    driver_resident_commands,
    driver_resident_context,
    driver_resident_cancellation,
    driver_noop_changes_keep_checked_index,
)

def last_cache_event(text):
    """The cache line of the program itself (scripts compile before it)."""
    lookups = ("nylon: cache hit", "nylon: cache miss", "nylon: cache entry")
    events = [line for line in text.splitlines() if line.startswith(lookups)]
    return events[-1] if events else ""


def cache_files(kind):
    return [path for path in (support.evidence / "cache" / kind).rglob("*")
            if path.is_file()]


def program_cache_files(kind):
    entries = [path for path in cache_files("entries")
               if not path.name.startswith(("unit-", "trace-", "runtime-"))]
    if kind == "entries":
        return entries
    digests = {line.split()[1] for path in entries
               for line in path.read_text().splitlines() if line.startswith("file ")}
    return [path for path in cache_files("blobs") if path.name in digests]


def cache_bytes():
    return sum(path.stat().st_size
               for kind in ("entries", "blobs") for path in cache_files(kind))


def path_dependency():
    app = packages("path-dependency/app")
    build_and_run(app)
    lock = lock_of(app)
    assert 'name: "units"' in lock and "sha256-tree-2:" in lock, lock
    build_and_run(app, "--locked")
    assert lock_of(app) == lock, "an unchanged build rewrote the lock"
    invoke(["check", app, "--frozen"])
    edit(packages("path-dependency/units/src/lib.ny"), "21", "21 + 0")
    invoke(["build", app, "--locked", "-o", support.evidence / "x"], 1,
           ["--locked", "units"])
    invoke(["check", app])
    assert lock_of(app) != lock, "the lock was not refreshed"
    invoke(["check", app, "--locked"])


def restricted_dependency_visibility():
    app = packages("path-dependency/app")
    library = packages("path-dependency/units/src/lib.ny")
    library.write_text("internal fn secret(): i32 { 21 }\n"
                       "pub fn base(): i32 { secret() }\n")
    build_and_run(app)
    main = app / "src/main.ny"
    main.write_text("import units.secret\nfn main(): i32 { secret() }\n")
    text = invoke(["check", app], 1,
                  ["error[name]", "unresolved, inaccessible, ambiguous or "
                   "cyclic import"])
    assert re.search(r"main\.ny:1:1", text), text


def package_name_roots_own_modules():
    app = packages("path-dependency/app")
    (app / "src/main.ny").write_text(
        "module inner {\n    import path_app.helper.value\n"
        "    pub fn get(): i32 { value() }\n}\n"
        "fn main(): i32 { inner.get() - 42 }\n")
    (app / "src/helper.ny").write_text("pub fn value(): i32 { 42 }\n")
    build_and_run(app)
    (app / "src/main.ny").write_text("import package.helper.value\n"
                                     "fn main(): i32 { value() - 42 }\n")
    invoke(["check", app], 1, "use the package name `path_app` instead")
    manifest = app / "nylon.pkg"
    manifest.write_text(manifest.read_text().replace(
        "mathlib: \"../mathlib\"", "mathlib: \"../mathlib\"\n    path-app: \"../mathlib\""))
    text = invoke(["check", app], 1, "has the name of its own package")
    assert re.search(r"nylon\.pkg:\d+:\d+", text), text


def nested_dependency_imports():
    app = packages("path-dependency/app")
    library = packages("path-dependency/mathlib/src")
    (app / "src/main.ny").write_text("import client.answer\nfn main(): i32 { answer() - 42 }\n")
    (app / "src/client.ny").write_text("import mathlib.answer as library_answer\npub fn answer(): i32 { library_answer() }\n")
    (library / "lib.ny").write_text("pub import nested.value as answer\n")
    units = packages("path-dependency/units/src/lib.ny")
    units.write_text(units.read_text() + "\npub macro number { () => { 21 }; }\n")
    (library / "nested.ny").write_text(
        "import units.base\nimport units.number\n"
        "pub fn value(): i32 { base() + units.base() + number!() - 21 }\n")
    build_and_run(app)
    (library / "nested.ny").write_text(
        "module units { pub fn base(): i32 { 100 } }\n"
        "pub fn value(): i32 { self.units.base() - units.base() - 37 }\n")
    build_and_run(app)
    app = packages("registry-resolution/app")
    shapes = packages("registry/shapes/1.2.0/src")
    (shapes / "lib.ny").write_text("pub import nested.corners\n")
    (shapes / "nested.ny").write_text(
        "import util.value\npub fn corners(): i32 { value() }\n")
    build_and_run(app)


def configured_entry():
    app = packages("path-dependency/app")
    manifest = app / "nylon.pkg"
    manifest.write_text('name: "path-app"\nversion: "0.1.0"\nentry: "app.ny"\n'
                        'dependencies { mathlib: "../mathlib" }\n')
    (app / "app.ny").write_text((app / "src/main.ny").read_text())
    build_and_run(app)
    (app / "inspect.ny").write_text("fn main(): i32 { 42 }\n")
    original = manifest.read_text()
    manifest.write_text(original.replace('entry: "app.ny"',
        'entry { main: "app.ny", inspect: "inspect.ny" }'))
    build_and_run(app)
    output = support.evidence / "inspect"
    invoke(["build", app, "--entry", "inspect", "-o", output])
    assert exit_code(output) == 42
    for field in ('targets {}', 'entries {}', 'language: "0.0.0"'):
        manifest.write_text(original + field + '\n')
        invoke(["check", app], 1, "unknown key")
    for value in ('{ kind: "executable", source: "inspect.ny" }', 'none', '""'):
        manifest.write_text(original.replace('entry: "app.ny"',
            f'entry {{ main: "app.ny", inspect: {value} }}'))
        invoke(["check", app], 1, "error[package]")
    manifest.write_text(original.replace('entry: "app.ny"', 'entry: ""'))
    invoke(["check", app], 1, "nonempty path")
    manifest.write_text(original.replace('entry: "app.ny"', 'entry { inspect: "inspect.ny" }'))
    invoke(["check", app], 1, "an entry map must define 'main'")


def nylon_version():
    app = packages("path-dependency/app")
    manifest = app / "nylon.pkg"
    original = manifest.read_text()
    current = re.search(r"\b(\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)", invoke(["--version"])).group(1)
    manifest.write_text(original + f'nylon-version: "{current}"\n')
    invoke(["check", app])
    for value in ('"1"', '"nylon-1"', '"^1.0.0"', '1', 'none'):
        manifest.write_text(original + f'nylon-version: {value}\n')
        invoke(["check", app], 1, ["error[package]", "nylon-version"])
    future = str(int(current.split('.')[0]) + 1) + ".0.0"
    manifest.write_text(original + f'nylon-version: "{future}"\n')
    text = invoke(["check", app], 1, ["error[feature]", f"requires nylon {future}"])
    assert re.search(r"nylon\.pkg:\d+:\d+: error\[feature\]", text), text
    manifest.write_text(original)
    dependency = packages("path-dependency/units/nylon.pkg")
    dependency.write_text(dependency.read_text() + f'nylon-version: "{future}"\n')
    invoke(["check", app], 1, ["error[feature]", "package 'units'"])


def consumer_link_flags():
    """A sanitized compiler's archives need the sanitizer runtime at link."""
    return os.environ.get("NYLON_CONSUMER_LINK_FLAGS", "").split()


def standalone_entryless():
    directory = support.evidence / "entryless"
    directory.mkdir()
    source = directory / "helpers.ny"
    source.write_text("module nested {\n    pub fn main(): i32 { 7 }\n}\n"
                      "pub fn helper(): i32 { nested.main() }\n")
    invoke(["check", source, "--standalone"])
    invoke(["check", source, "--entryless"])
    invoke(["check", source, "--no-entry"])
    for artifact, suffix in (("llvm", ".ll"), ("ir", ".ir"), ("object", ".o")):
        output = directory / (artifact + suffix)
        invoke(["build", source, "--standalone", "--emit", artifact, "-o", output])
        assert output.is_file(), output
        if artifact == "llvm":
            assert "define i32 @main(" not in output.read_text()
        elif artifact == "ir":
            assert not re.search(r"^entry ", output.read_text(), re.M)
        else:
            assert output.read_bytes()[:4] in (b"\x7fELF", b"\xcf\xfa\xed\xfe",
                                                b"\xce\xfa\xed\xfe")
    output = directory / "helpers.a"
    invoke(["build", source, "--entryless", "--emit", "static", "-o", output])
    assert output.read_bytes()[:8] == b"!<arch>\n"
    output = directory / "executable"
    output.write_text("preserved")
    invoke(["build", source, "--standalone", "-o", output], 1,
           "missing entry function 'main'")
    assert output.read_text() == "preserved"
    invoke(["run", source], 1, "missing entry function 'main'")
    invoke(["build", source, "--emit", "executable", "--entryless", "-o", output],
           1, "cannot emit an executable")
    assert output.read_text() == "preserved"
    source.write_text("fn main(): i32 { 42 }\n")
    invoke(["check", source])
    for artifact, suffix in (("llvm", ".ll"), ("ir", ".ir"), ("object", ".o")):
        output = directory / ("present-" + artifact + suffix)
        invoke(["build", source, "--emit", artifact, "-o", output])
        if artifact == "llvm":
            assert "define i32 @main(" in output.read_text()
        elif artifact == "ir":
            assert re.search(r"^entry ", output.read_text(), re.M)
        suppressed = directory / ("suppressed-" + artifact + suffix)
        invoke(["build", source, "--entryless", "--emit", artifact, "-o", suppressed])
        if artifact == "llvm":
            assert "define i32 @main(" not in suppressed.read_text()
        elif artifact == "ir":
            assert not re.search(r"^entry ", suppressed.read_text(), re.M)
    source.write_text("fn main(value: i32): i32 { value }\n")
    invoke(["check", source], 1, "entry function must have no parameters and return i32")
    invoke(["check", source, "--entryless"])
    for artifact in ("llvm", "ir", "object"):
        output = directory / ("invalid-" + artifact)
        invoke(["build", source, "--emit", artifact, "-o", output], 1,
               "entry function must have no parameters and return i32")
        assert not output.exists()
    source.write_text("macro define_main { () => { fn main(): i32 { 42 } }; }\n"
                      "define_main!{}\n")
    invoke(["check", source])
    output = directory / "macro.ll"
    invoke(["build", source, "--emit", "llvm", "-o", output])
    assert "define i32 @main(" in output.read_text()
    source.write_text("@cfg(feature = \"unused\")\nfn main(): i32 { 42 }\n"
                      "pub fn helper(): i32 { 7 }\n")
    invoke(["check", source])
    invoke(["check", source, "--features", "unused"])
    output = directory / "conditional.ll"
    invoke(["build", source, "--emit", "llvm", "-o", output])
    assert "define i32 @main(" not in output.read_text()
    invoke(["build", source, "--features", "unused", "--emit", "llvm", "-o", output])
    assert "define i32 @main(" in output.read_text()
    app = packages("path-dependency/app")
    invoke(["check", app, "--entryless"], 2, "only supported for standalone source files")
    invoke(["build", app, "--entryless"], 2, "only supported for standalone source files")
    (app / "src/main.ny").write_text("pub fn helper(): i32 { 7 }\n")
    invoke(["check", app], 1, "missing entry function 'main'")


def library_entries():
    app = packages("path-dependency/app")
    manifest = app / "nylon.pkg"
    original = 'name: "native-library"\nversion: "1.0.0"\nkind: "library"\n'
    manifest.write_text(original)
    (app / "src/lib.ny").write_text('@export_name("nylon_answer")\nextern "C" fn answer(value: i32): i32 { value + 2 }\n')
    invoke(["check", app])
    cxx = os.environ.get("CXX") or shutil.which("clang++")
    assert cxx, "the pinned Clang C++ linker must be on PATH or CXX"
    caller = support.evidence / "caller.cpp"
    caller.write_text('extern "C" int nylon_answer(int);\nint main() { return nylon_answer(40) - 42; }\n')
    shared_suffix = ".dylib" if sys.platform == "darwin" else ".so"
    for profile in ("debug", "release"):
        prefix = support.evidence / ("native-" + profile)
        manifest.write_text(original + 'emit: ["static", "shared", "llvm"]\n')
        text = invoke(["build", app, "-o", prefix, "--profile", profile,
                       "--explain"])
        assert text.count("nylon: backend lowering ") == 1, text
        assert text.count("nylon: backend object ") == 1, text
        for suffix in (".a", shared_suffix):
            executable = support.evidence / ("caller-" + profile + suffix)
            result = processes.run([cxx, "-fuse-ld=lld", *consumer_link_flags(), str(caller), str(prefix) + suffix,
                                     "-Wl,-rpath," + str(prefix.parent), "-pthread", "-o", str(executable)], capture_output=True, text=True)
            assert result.returncode == 0, result.stderr
            assert exit_code(executable) == 0
        assert 'define i32 @main(' not in Path(str(prefix) + ".ll").read_text()
    invoke(["run", app], 1, "a library entry cannot emit an executable")
    invoke(["build", app, "--emit", "executable", "-o", support.evidence / "bad"], 1,
           "a library entry cannot emit an executable")
    invoke(["build", app, "--emit", "package", "-o", support.evidence / "bad"], 1,
           "error[feature]")
    manifest.write_text(original + 'emit: "package"\n')
    invoke(["check", app])
    manifest.write_text(original)
    freestanding = support.evidence / "freestanding.a"
    invoke(["build", app, "-o", freestanding, "--freestanding", "--cc", "missing-nylon-linker"])
    result = processes.run([cxx, "-fuse-ld=lld", *consumer_link_flags(), str(caller), str(freestanding), "-o", str(support.evidence / "freestanding")],
                            capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    assert exit_code(support.evidence / "freestanding") == 0
    prefix = support.evidence / "preserved"
    Path(str(prefix) + ".ll").write_text("existing output")
    manifest.write_text(original + 'emit: ["llvm", "shared"]\n')
    invoke(["build", app, "--cc", "missing-nylon-linker", "-o", prefix], 1, "error[link]")
    assert Path(str(prefix) + ".ll").read_text() == "existing output"
    manifest.write_text('name: "native-library"\nversion: "1.0.0"\nentry {\n'
                        'main { kind: "library", path: "src/lib.ny" }\n'
                        'inspect: "inspect.ny"\n}\n')
    (app / "inspect.ny").write_text("fn main(): i32 { 42 }\n")
    output = support.evidence / "inspect"
    invoke(["build", app, "--entry", "inspect", "-o", output])
    assert exit_code(output) == 42
    invoke(["build", app, "--entry", "inspect", "--emit", "static", "-o", output], 1,
           "library emission requires a library entry")
    for field in ('kind: "library"', 'emit: "object"'):
        manifest.write_text(manifest.read_text() + field + '\n')
        invoke(["check", app], 1, "declares 'kind' and 'emit' per entry")
        manifest.write_text(manifest.read_text().rsplit(field, 1)[0])
    for field in ('emit: []', 'emit: ["static", "static"]', 'emit: "executable"', 'kind: "bad"'):
        manifest.write_text('name: "native-library"\nversion: "1.0.0"\n' +
                            ('kind: "library"\n' if not field.startswith('kind:') else '') + field + '\n')
        invoke(["check", app], 1, "error[package]")


def multi_output_objects():
    app = packages("incremental/app")
    manifest = app / "nylon.pkg"
    original = manifest.read_text()
    main = app / "src/main.ny"
    original_source = main.read_text()
    for profile, sanitizer, formats in (
            ("debug", [], ["object", "llvm", "executable", "ir"]),
            ("release", [], ["llvm", "executable", "object", "ir"]),
            ("debug", ["--sanitize", "address"],
             ["executable", "llvm", "object"])):
        manifest.write_text(original + "emit: " + json.dumps(formats) + "\n")
        global_assembly = profile == "debug" and not sanitizer
        main.write_text(
            'module math\n'
            'static VALUE: i32 = 42\n'
            'extern "C" { static ADDRESS: ptr<read i32>; }\n'
            'global_asm!(".data\\n.globl {address}\\n.p2align 3\\n'
            '{address}:\\n.quad {value}\\n.text", '
            'address = sym ADDRESS, value = sym VALUE)\n'
            'fn main(): i32 {\n'
            '    let answer = core.hint.black_box(math.answer())\n'
            '    unsafe { *ADDRESS - answer }\n'
            '}\n' if global_assembly else original_source)
        prefix = support.evidence / ("outputs-" + profile + ("-asan" if sanitizer else ""))
        arguments = ["--profile", profile, *sanitizer, "--no-cache"]
        text = invoke(["build", app, "-o", prefix, *arguments, "--explain"])
        assert text.count("nylon: backend lowering ") == 1, text
        assert text.count("nylon: backend object ") == 1, text
        assert exit_code(prefix) == 0
        if global_assembly:
            assert "module asm " in Path(str(prefix) + ".ll").read_text()
        for format, suffix in (("object", ".o"), ("llvm", ".ll")):
            standalone = support.evidence / ("standalone" + suffix)
            invoke(["build", app, "--emit", format, "-o", standalone,
                    *arguments])
            assert Path(str(prefix) + suffix).read_bytes() == standalone.read_bytes()
        if "ir" in formats:
            assert Path(str(prefix) + ".ir").is_file()
    before = {suffix: Path(str(prefix) + suffix).read_bytes()
              for suffix in ("", ".o", ".ll")}
    manifest.write_text(original + 'emit: ["object", "llvm", "executable"]\n')
    invoke(["build", app, "-o", prefix, "--cc", "missing-nylon-linker",
            "--no-cache"], 1, "error[link]")
    for suffix, content in before.items():
        assert Path(str(prefix) + suffix).read_bytes() == content


def development_dependencies():
    app = packages("path-dependency/app")
    manifest = app / "nylon.pkg"
    original = manifest.read_text()
    manifest.write_text(original + 'dev-dependencies { extra: "../../features/extra" }\n')
    (app / "src/main.ny").write_text('fn main(): i32 { 0 }\n')
    current = re.search(r"\b(\d+)\.\d+\.\d+", invoke(["--version"]))
    future = str(int(current.group(1)) + 1) + ".0.0"
    extra = packages("features/extra/nylon.pkg")
    extra.write_text(extra.read_text() + f'nylon-version: "{future}"\n')
    invoke(["check", app])
    for command in ("test", "bench"):
        invoke([command, app], 1, ["error[feature]", f"package 'extra' requires nylon {future}"])
    (app / "src/main.ny").write_text('import extra.value\nfn main(): i32 { value() }\n')
    invoke(["check", app], 1, "error[name]")


def missing_lock_locked():
    app = packages("path-dependency/app")
    invoke(["check", app, "--locked"], 1, "nylon.lock")
    assert not (app / "nylon.lock").exists()


def lock_corruption():
    app = packages("path-dependency/app")
    invoke(["check", app])
    lock = lock_of(app)
    (app / "nylon.lock").write_text(lock + "broken {\n")
    invoke(["check", app], 1, "nylon.lock")
    (app / "nylon.lock").write_text(lock)
    edit(app / "nylon.lock", 'version: 3\n', 'version: 99\n')
    invoke(["check", app], 1, "nylon.lock")


def registry_resolution():
    app = packages("registry-resolution/app")
    build_and_run(app)
    lock = lock_of(app)
    assert 'version: "1.2.0"' in lock and 'version: "1.3.0"' in lock, lock
    assert "1.4.0" not in lock, "a yanked version was selected"
    # A new release does not move a locked package.
    new = packages("registry/util/1.3.5")
    shutil.copytree(packages("registry/util/1.3.0"), new)
    edit(new / "nylon.pkg", "1.3.0", "1.3.5")
    edit(new / "src/lib.ny", "13", "99")
    build_and_run(app, "--locked")
    assert lock_of(app) == lock
    data = packages("registry/util/1.3.0/spec.txt")
    data.write_text("changed build input\n")
    invoke(["check", app, "--locked"], 1, "checksum mismatch")
    data.unlink()
    linked = packages("registry/util/1.3.0/linked")
    linked.symlink_to(support.evidence, target_is_directory=True)
    invoke(["check", app, "--locked"], 1, "source link outside")
    linked.unlink()
    # Tampering with a locked registry package is always rejected.
    edit(packages("registry/util/1.3.0/src/lib.ny"), "13", "13 + 0")
    invoke(["check", app], 1, "checksum mismatch")
    invoke(["check", app, "--locked"], 1, "checksum mismatch")


def version_conflict():
    app = packages("resolution/app")
    edit(packages("resolution/right/nylon.pkg"), "=1.0.0", "^2")
    invoke(["check", app], 0)
    lock = lock_of(app)
    assert 'name: "util"\n        version: "1.3.0"' in lock, lock
    assert 'name: "util"\n        version: "2.0.0"' in lock, lock
    edit(packages("resolution/right/nylon.pkg"), "^2", "=1.0.0")
    (app / "nylon.lock").unlink()


def wildcard_version_bounds():
    app = support.evidence / "wildcard-app"
    (app / "src").mkdir(parents=True)
    (app / "src/main.ny").write_text("fn main(): i32 { 0 }\n")
    release = packages("registry/util/1.2.0")
    shutil.copytree(packages("registry/util/1.3.0"), release)
    edit(release / "nylon.pkg", "1.3.0", "1.2.0")
    manifest = app / "nylon.pkg"
    for requirement, expected in (("1.2.*", "1.2.0"), ("1.2.x", "1.2.0"),
                                  ("1.*", "1.3.0"), ("1.2", "1.3.0")):
        manifest.write_text(
            'name: "wildcard-app"\nversion: "0.1.0"\n'
            'registry { path: "../registry" }\n'
            f'dependencies {{ util: "{requirement}" }}\n')
        (app / "nylon.lock").unlink(missing_ok=True)
        invoke(["check", app])
        assert f'version: "{expected}"' in lock_of(app), lock_of(app)
def backtracking():
    app = packages("resolution/app")
    build_and_run(app)
    lock = lock_of(app)
    assert 'name: "util"\n        version: "1.0.0"' in lock, lock


def cycle_backtracking():
    root = support.evidence / "cycle-backtracking"
    app = root / "app"
    (app / "src").mkdir(parents=True)
    (app / "src/main.ny").write_text("fn main(): i32 { 0 }\n")
    (app / "nylon.pkg").write_text(
        'name: "app"\nversion: "0.1.0"\nregistry { path: "../registry" }\n'
        'dependencies { alpha: "^1", beta: "^1" }\n')
    for name, version, dependencies in (
            ("alpha", "1.1.0", 'dependencies { beta: "^1" }\n'),
            ("alpha", "1.0.0", ""),
            ("beta", "1.0.0", 'dependencies { alpha: "^1" }\n')):
        package = root / "registry" / name / version
        (package / "src").mkdir(parents=True)
        (package / "src/lib.ny").write_text("pub fn value(): i32 { 0 }\n")
        (package / "nylon.pkg").write_text(
            f'name: "{name}"\nversion: "{version}"\nkind: "library"\n' + dependencies)
    invoke(["check", app])
    lock = lock_of(app)
    assert 'name: "alpha"\n        version: "1.0.0"' in lock, lock
    assert 'version: "1.1.0"' not in lock, lock
    invoke(["check", app, "--locked"])
    manifest = root / "registry" / "alpha" / "1.0.0" / "nylon.pkg"
    manifest.write_text(manifest.read_text() + 'dependencies { beta: "^1" }\n')
    (app / "nylon.lock").unlink()
    invoke(["check", app], 1, [
        "dependency cycle: alpha 1.0.0 -> beta 1.0.0 -> alpha 1.0.0",
        "cyclic package compilation is not supported"])


def lock_publication_isolated():
    app = packages("path-dependency/app")
    sentinel = support.evidence / "unrelated-output"
    sentinel.write_bytes(b"preserve another writer's output")
    shared = app / "nylon.lock.tmp"
    shared.symlink_to(sentinel)
    invoke(["check", app])
    assert sentinel.read_bytes() == b"preserve another writer's output"
    expected = lock_of(app)
    dependency = app.parent / "mathlib"
    staging = dependency / ".nylon-lock-stage"
    staging.mkdir(exist_ok=True)
    staged = staging / "nylon.lock.tmp.repro"
    staged.write_text("unpublished lock")
    invoke(["check", app, "--locked"])
    staged.unlink()
    invoke(["check", app, "--locked"])
    user_input = dependency / staged.name
    user_input.write_text("ordinary package input")
    invoke(["check", app, "--locked"], 1, "content changed")
    user_input.unlink()
    (app / "nylon.lock").unlink()
    environment = {**os.environ, "NYLON_CACHE_DIR": str(support.evidence / "cache")}
    commands = [subprocess.Popen([str(support.nylon), "check", str(app)], env=environment,
                                 text=True, stdout=subprocess.PIPE,
                                 stderr=subprocess.PIPE) for _ in range(8)]
    try:
        for command in commands:
            stdout, stderr = command.communicate(timeout=90)
            assert command.returncode == 0, stdout + stderr
    finally:
        for command in commands:
            if command.poll() is None:
                command.kill()
                command.wait()
    assert lock_of(app) == expected
    assert sentinel.read_bytes() == b"preserve another writer's output"
    invoke(["check", app, "--locked"])


def offline():
    app = packages("registry-resolution/app")
    edit(app / "nylon.pkg", 'registry {\n    path: "../../registry"\n}\n', "")
    invoke(["check", app], 1, "no registry is configured")
    invoke(["check", app, "--offline"], 1, "no registry is configured")
    invoke(["check", app, "--offline", "--registry", support.evidence / "registry"], 0)
    app = packages("registry-resolution/app")
    edit(app / "nylon.pkg", 'shapes: "^1"', 'shapes: "^1"\nmissing: "^1"')
    invoke(["check", app, "--offline", "--registry", support.evidence / "registry"], 1,
           ["missing", "offline mode never fetches"])


def features():
    app = packages("features/app")
    # Root and dependency `@cfg` test their own resolved feature sets.
    build_and_run(app)
    build_and_run(app, "--features", "fancy")
    assert 'name: "extra"' in lock_of(app)
    invoke(["check", app, "--features", "nope"], 1, "no feature 'nope'")
    edit(app / "nylon.pkg", "default: []", 'default: ["fancy"]')
    build_and_run(app)
    build_and_run(app, "--no-default-features")
    main = app / "src/main.ny"
    edit(main, "@cfg(not(feature = \"fancy\"))\nfn main(): i32 { widget.base() - 100 }\n", "")
    edit(main, "@cfg(feature = \"fancy\")\n", "")
    invoke(["check", app, "--no-default-features"], 1, "unresolved value \'extra\'")


def coexisting_versions():
    app = packages("coexisting-versions/app")
    output = support.evidence / "out.bin"
    invoke(["build", app, "-o", output])
    result = processes.run([str(output)], capture_output=True, text=True)
    assert result.returncode == 0, (
        f"{app}: program exited {result.returncode}")
    assert result.stdout == "alpha-1\nalpha-2\n", result.stdout
    lock = lock_of(app)
    assert 'name: "alpha"\n        version: "1.0.0"' in lock, lock
    assert 'name: "alpha"\n        version: "2.0.0"' in lock, lock


def git_source():
    app = packages("git-source/app")
    repository = packages("git-source/repository")
    repository.mkdir(parents=True)
    app.mkdir(parents=True)
    (repository / "src").mkdir()
    (app / "src").mkdir()
    (repository / "nylon.pkg").write_text(
        'name: "gitlib"\nversion: "0.1.0"\nkind: "library"\n'
        'dependencies { helper { path: "helper" } }\n')
    (repository / "src/lib.ny").write_text("pub fn value(): i32 { 7 }\n")
    (repository / "helper/src").mkdir(parents=True)
    (repository / "helper/nylon.pkg").write_text(
        'name: "helper"\nversion: "0.1.0"\nkind: "library"\n')
    (repository / "helper/src/lib.ny").write_text("pub fn value(): i32 { 1 }\n")
    (app / "src/main.ny").write_text(
        "fn main(): i32 { gitlib.value() - 7 }\n")
    processes.run(["git", "init", repository], check=True,
                   capture_output=True, text=True)
    processes.run(["git", "-C", repository, "checkout", "-b", "main"],
                   check=True, capture_output=True, text=True)
    processes.run(["git", "-C", repository, "config", "user.name",
                    "nylon package test"], check=True, capture_output=True)
    processes.run(["git", "-C", repository, "config", "user.email",
                    "packages-test@example.invalid"], check=True,
                   capture_output=True)
    processes.run(["git", "-C", repository, "add", "nylon.pkg",
                    "src/lib.ny", "helper"], check=True, capture_output=True)
    processes.run(["git", "-C", repository, "commit", "--no-gpg-sign", "-m", "first"],
                   check=True, capture_output=True)
    first = processes.run(
        ["git", "-C", repository, "rev-parse", "HEAD"], check=True,
        capture_output=True, text=True).stdout.strip()
    processes.run(["git", "-C", repository, "branch", "other", first],
                   check=True, capture_output=True)
    processes.run(["git", "-C", repository, "tag", "--no-sign", "first", first],
                   check=True, capture_output=True)
    (app / "nylon.pkg").write_text(
        'name: "git-app"\nversion: "0.1.0"\n'
        'dependencies {\n'
        f'    gitlib {{ git: "{repository.as_uri()}", branch: "main" }}\n'
        '}\n')
    build_and_run(app)
    lock = lock_of(app)
    assert first in lock and "sha256-tree-2:" in lock, lock
    invoke(["check", app, "--locked", "--cache-dir", support.evidence / "other-cache", "--standalone"])
    assert lock_of(app) == lock
    invoke(["check", app, "--offline", "--locked"])
    edit(repository / "src/lib.ny", "{ 7 }", "{ 8 }")
    processes.run(["git", "-C", repository, "add", "src/lib.ny"],
                   check=True, capture_output=True)
    processes.run(["git", "-C", repository, "commit", "--no-gpg-sign", "-m", "second"],
                   check=True, capture_output=True)
    invoke(["check", app, "--locked"], 1, "--locked forbids changing it")
    invoke(["check", app, "--offline", "--locked"])
    assert lock_of(app) == lock
    second = processes.run(
        ["git", "-C", repository, "rev-parse", "HEAD"], check=True,
        capture_output=True, text=True).stdout.strip()
    manifest = app / "nylon.pkg"
    original = manifest.read_text()
    for selector in ('branch: "other"', f'rev: "{first}"',
                     'tag: "first"', f'rev: "{second}"'):
        manifest.write_text(original.replace('branch: "main"', selector))
        invoke(["check", app, "--frozen"], 1, "--locked forbids changing it")
        assert lock_of(app) == lock
    manifest.write_text(original)
    invoke(["check", app, "--frozen"])
    (app / "nylon.lock").write_text(re.sub(
        r"^        git_selectors:.*\n", "",
        lock.replace("version: 3\n", "version: 2\n"), flags=re.MULTILINE))
    invoke(["check", app, "--frozen"], 1, "lock format requires")
    invoke(["check", app])
    assert lock_of(app).startswith(
        "// Generated by nylon; edit nylon.pkg to change dependencies.\n"
        "version: 3\n")
    invoke(["check", app, "--frozen"])


def git_concurrent_output():
    if os.name == "nt":
        print("SKIP git_concurrent_output: POSIX git wrapper")
        return
    root = support.evidence / "git-concurrent"
    root.mkdir()
    git = shutil.which("git")
    assert git
    barrier = root / "barrier"
    barrier.mkdir()
    wrapper = root / "git"
    wrapper.write_text(
        "#!/usr/bin/env python3\n"
        "import os, pathlib, subprocess, sys, time\n"
        "result = subprocess.run([os.environ['REAL_GIT'], *sys.argv[1:]], "
        "stdout=subprocess.PIPE)\n"
        "sys.stdout.buffer.write(result.stdout)\n"
        "sys.stdout.buffer.flush()\n"
        "if sys.argv[1:][-3:] == ['--verify', '--end-of-options', 'HEAD^{commit}']:\n"
        "    barrier = pathlib.Path(os.environ['GIT_BARRIER'])\n"
        "    (barrier / str(os.getpid())).touch()\n"
        "    deadline = time.monotonic() + 30\n"
        "    while len(list(barrier.iterdir())) < 2:\n"
        "        if time.monotonic() > deadline: sys.exit(2)\n"
        "        time.sleep(0.01)\n"
        "    time.sleep(0.1 if os.getpid() == "
        "min(int(p.name) for p in barrier.iterdir()) else 0.5)\n"
        "sys.exit(result.returncode)\n")
    wrapper.chmod(0o755)
    apps = []
    for name in ("first", "second"):
        repo, app = root / f"{name}-repo", root / f"{name}-app"
        (repo / "src").mkdir(parents=True)
        (repo / "nylon.pkg").write_text(
            f'name: "{name}"\nversion: "0.1.0"\nkind: "library"\n')
        (repo / "src/lib.ny").write_text("pub fn value(): i32 { 0 }\n")
        processes.run([git, "init", repo], check=True, capture_output=True)
        processes.run([git, "-C", repo, "add", "."], check=True, capture_output=True)
        processes.run([git, "-C", repo, "-c", "user.name=Test", "-c",
                       "user.email=test@example.invalid", "commit", "--no-gpg-sign",
                       "-m", name],
                      check=True, capture_output=True)
        (app / "src").mkdir(parents=True)
        (app / "src/main.ny").write_text("fn main(): i32 { 0 }\n")
        (app / "nylon.pkg").write_text(
            f'name: "{name}-app"\nversion: "0.1.0"\n'
            f'dependencies {{ {name} {{ git: "{repo.as_uri()}" }} }}\n')
        apps.append(app)
    env = {**os.environ, "PATH": f"{root}{os.pathsep}{os.environ['PATH']}",
           "REAL_GIT": git, "GIT_BARRIER": str(barrier),
           "NYLON_CACHE_DIR": str(root / "cache")}
    commands = [subprocess.Popen([str(support.nylon), "check", str(app), "--standalone"],
                                 env=env,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                 text=True) for app in apps]
    try:
        results = [command.communicate(timeout=90) for command in commands]
    finally:
        for command in commands:
            if command.poll() is None:
                command.kill()
                command.wait()
    for command, (stdout, stderr) in zip(commands, results):
        assert command.returncode == 0, stdout + stderr


def host_target_separation():
    app = packages("host-target-separation/app")
    build_and_run(app)
    lock = lock_of(app)
    assert ('name: "helper"' in lock and '"host"' in lock and
            '"target"' in lock), lock


def manifest_diagnostics():
    app = packages("path-dependency/app")
    manifest = app / "nylon.pkg"
    original = manifest.read_text()
    manifest.write_text(original.replace("name:", "name =", 1))
    invoke(["check", app], 1, "nylon.pkg:1")
    manifest.write_text(original.replace('name: "path-app"',
                                         'name: "path-app"\nbogus: 1'))
    invoke(["check", app], 1, "bogus")
    manifest.write_text(original.replace(
        'mathlib: "../mathlib"',
        'mathlib { git: "https://example.invalid/x.git" }'))
    invoke(["check", app], 1, "git")
    manifest.write_text(original.replace(
        'mathlib: "../mathlib"',
        'mathlib { path: "../mathlib", version: "^1.q" }'))
    invoke(["check", app], 1, "version")
    manifest.write_text(original.replace('"../mathlib"', '"../nowhere"'))
    invoke(["check", app], 1, "nowhere")
    manifest.write_text(original)
    # A dependency cycle names the path.
    units = packages("path-dependency/units/nylon.pkg")
    units.write_text(units.read_text() + 'dependencies { mathlib: "../mathlib" }\n')
    invoke(["check", app], 1, "mathlib 0.3.1 -> units 0.1.4 -> mathlib 0.3.1")


def data_format():
    app = packages("path-dependency/app")
    manifest = app / "nylon.pkg"
    original = manifest.read_text()
    manifest.write_text('/* outer /* nested */ comment */\r\n{\r\n' +
                        original.replace('"path-app"', '"path\\u{2d}app"')
                        .replace('"../mathlib"', '"..\\x2fmathlib"') +
                        ', // trailing comma\n}\n')
    invoke(["check", manifest])
    manifest.write_text(original)
    invoke(["check", app])
    cases = [
        ('name: "a"\nname: "b"\n', "duplicate key 'name'"),
        ('nylon-version: "0.0.0"\n"nylon-version": "1.0.0"\n', "duplicate key 'nylon-version'"),
        ('name: "a" version: "0.1.0"\n', "between entries"),
        ('name: "a"\nversion: ["0.1.0"\n', "unterminated list"),
        ('name: "a"\ndependencies {\n', "unterminated object"),
        ('name: "\\u{d800}"\n', "invalid Unicode scalar"),
        ('name: "\\u{110000}"\n', "invalid Unicode scalar"),
        ('name: "\\x80"\n', "text byte escape"),
        ('name: "\\q"\n', "invalid string escape"),
        ('name: "unterminated\n', "unescaped control character"),
        ('name: "a"\n/* unterminated', "unterminated block comment"),
        ('name: 1.\n', "digits after decimal point"),
        ('name: 1e+\n', "exponent digits"),
        ('name: 01\n', "invalid decimal number"),
        ('name: 9223372036854775808\n', "integer out of range"),
        ('name: ${ENV}\n', "expected a data value"),
        ('[package]\nname = "a"\n', "expected a data value"),
        ('description: ' + '[' * 130 + 'none' + ']' * 130, "nesting limit"),
    ]
    for text, message in cases:
        manifest.write_text(text)
        result = invoke(["check", app], 1, ["error[manifest]", message])
        assert re.search(r"nylon\.pkg:\d+:\d+: error\[manifest\]", result), result
    for value in ("none", "true", "1.5e-2", "-9223372036854775808"):
        manifest.write_text(f'name: {value}\nversion: "0.1.0"\n')
        invoke(["check", app], 1, ["error[package]", "'name' must be a string"])
    manifest.write_bytes(b'name: "\xff"\n')
    invoke(["check", app], 1, ["error[manifest]", "not valid UTF-8"])
    manifest.write_text(original.replace('mathlib: "../mathlib"', 'mathlib: "mathlib"'))
    invoke(["check", app], 1, "invalid version requirement")


def lock_structure():
    app = packages("path-dependency/app")
    invoke(["check", app])
    path = app / "nylon.lock"
    original = path.read_text()
    assert "packages: [" in original
    cases = [
        ('version: 2\npackages: [none]\n', "lock package must be an object"),
        ('version: 2\npackages: []\nbogus: true\n', "unknown lock key"),
        ('version: 2\npackages: none\n', "must be a list of objects"),
        ('version: 2\n', "must be a list of objects"),
        (original.replace('packages: [', 'packages: [\n{ id: "bad", name: "bad", version: "0.1.0", source: "root", dependencies: ["absent"] },', 1),
         "unknown locked dependency"),
    ]
    for text, message in cases:
        path.write_text(text)
        invoke(["check", app], 1, ["error[lock]", message])
    path.write_text(original)
    invoke(["check", app, "--locked"])
    assert path.read_text() == original


def incremental_reuse():
    app = packages("incremental/app")
    first, built = explained(app)
    assert "cache miss" in first and "cache stored" in first, first
    assert exit_code(built) == 0
    bytes_built = built.read_bytes()
    second, reused = explained(app)
    assert "cache hit" in second, second
    assert reused.read_bytes() == bytes_built
    assert os.access(reused, os.X_OK) and exit_code(reused) == 0
    # Check the mode bits: os.access reports root as able to write any file.
    blob_mode = cache_files("blobs")[0].stat().st_mode
    assert not blob_mode & 0o222, "shared blob is writable"
    # An incremental result equals a clean build without any cache.
    # The linker embeds the output's file name, so compare like names.
    clean = support.evidence / "clean" / "out.bin"
    clean.parent.mkdir(exist_ok=True)
    invoke(["build", app, "-o", clean, "--no-cache"])
    assert clean.read_bytes() == bytes_built


def shipped_library_selector():
    source = support.evidence / "shipped.ny"
    source.write_text('fn main(): i32 { "x".len() as i32 - 1 }\n')
    shipped = support.evidence / "shipped-store"
    environment = {"NYLON_SHIPPED_STORE": str(shipped)}
    library = Path(__file__).resolve().parents[2] / "library"
    producer_library = []
    if os.name == "posix":
        alias = support.evidence / "library-alias"
        alias.mkdir()
        (alias / "core").symlink_to(library / "core", target_is_directory=True)
        producer_library = ["--library-dir", alias]
    producer = invoke_result(["check", source, "--prepare-shipped-library",
                              "--cache-dir", shipped, "--explain",
                              *producer_library], environment)
    assert producer.returncode == 0, producer.stderr
    before = {path: path.stat().st_mtime_ns
              for path in (shipped / "entries").rglob("*") if path.is_file()}
    arguments = ["check", source, "--standalone", "--explain"]
    consumer = invoke_result(arguments, environment)
    assert consumer.returncode == 0, consumer.stderr
    assert "shipped library selector hit core" in consumer.stderr, consumer.stderr
    assert re.search(r"checked library interface cache hit core [0-9a-f]+ "
                     r"\(authenticated\)", consumer.stderr), consumer.stderr
    assert all(path.stat().st_mtime_ns == stamp for path, stamp in before.items())
    macro = support.evidence / "shipped-macro.ny"
    macro.write_text("fn main(): i32 { core.assert_matches!(1i32, 1i32); 0 }\n")
    expanded = invoke_result(["check", macro, "--standalone", "--explain"],
                             environment)
    assert expanded.returncode == 0 and "(authenticated)" in expanded.stderr, expanded.stderr
    output = support.evidence / "shipped-program"
    built = invoke_result(["build", source, "--standalone", "--explain",
                           "-o", output], environment)
    assert built.returncode == 0 and exit_code(output) == 0, built.stderr
    assert "(authenticated)" in built.stderr, built.stderr
    invalid = support.evidence / "shipped-invalid.ny"
    invalid.write_text('fn main(): bool { "x".len() }\n')
    rejected = invoke_result(["check", invalid, "--standalone", "--explain"],
                             environment)
    assert rejected.returncode == 1, rejected.stderr
    assert "(authenticated)" in rejected.stderr and "error[type]" in rejected.stderr, rejected.stderr
    archive = max((path for path in (shipped / "blobs").rglob("*") if path.is_file()),
                  key=lambda path: path.stat().st_size)
    corrupted = bytearray(archive.read_bytes())
    corrupted[len(corrupted) // 2] ^= 0xFF
    archive.chmod(0o644)
    archive.write_bytes(corrupted)
    recovered = invoke_result(arguments, environment)
    assert recovered.returncode == 0, recovered.stderr
    assert "checked library interface cache corrupt core" in recovered.stderr, recovered.stderr
    editable = invoke_result([*arguments, "--library-dir", library], environment)
    assert editable.returncode == 0, editable.stderr
    assert "shipped library selector hit" not in editable.stderr, editable.stderr


def checked_core_reuse():
    directory = support.evidence / "checked-core"
    directory.mkdir()
    library = directory / "library"
    shutil.copytree(Path(__file__).resolve().parents[2] / "library" / "core",
                    library / "core")
    core = library / "core" / "module.ny"
    core.write_text(core.read_text() +
                    "\nfn reuse_helper(value: i32): i32 { value + 1 }\n"
                    "pub const fn reuse_constant(value: i32): i32 { value + 1 }\n"
                    "pub fn reuse_generic<T: Copy>(value: T): T { value }\n"
                    "pub fn reuse_value(value: i32): i32 { reuse_helper(value) }\n"
                    "pub interface ReusableConstant { const VALUE: Self; }\n"
                    "pub type ReusableValue {}\n"
                    "extend ReusableValue implements ReusableConstant { "
                    "const VALUE = ReusableValue() }\n"
                    "pub fn reuse_associated<T: ReusableConstant>(): T { "
                    "T.(ReusableConstant).VALUE }\n")
    first = directory / "first.ny"
    second = directory / "second.ny"
    first.write_text("const VALUE: i32 = core.reuse_constant(20)\n"
                     "fn main(): i32 {\n"
                     "    let _ = core.reuse_associated<core.ReusableValue>()\n"
                     "    core.reuse_generic(core.reuse_value(VALUE)) - 22\n"
                     "}\n")
    second.write_text("const VALUE: i32 = core.reuse_constant(40)\n"
                      "fn main(): i32 {\n"
                      "    let wide = core.reuse_generic(42u64)\n"
                      "    if wide != 42u64 { return 1 }\n"
                      "    let _ = core.reuse_associated<core.ReusableValue>()\n"
                      "    core.reuse_value(VALUE) - 42\n"
                      "}\n")
    arguments = ["--standalone", "--library-dir", library]
    cold, program = explained(first, *arguments)
    assert exit_code(program) == 0
    assert "checked library interface cache stored core " in cold, cold
    warm, program = explained(second, *arguments)
    assert exit_code(program) == 0
    assert "cache miss" in last_cache_event(warm), warm
    assert "checked library interface cache hit core " in warm, warm
    assert "library object cache hit core " in warm, warm
    prefix = next(line.rsplit(" ", 1)[-1] for line in cold.splitlines()
                  if "checked library interface cache stored core " in line)
    entry = next(path for path in cache_files("entries")
                 if path.name.startswith(prefix))
    digest = entry.read_text().split()[1]
    blob = next(path for path in cache_files("blobs") if path.name == digest)
    corrupted = bytearray(blob.read_bytes())
    corrupted[len(corrupted) // 2] ^= 0xFF
    blob.chmod(0o644)
    blob.write_bytes(corrupted)
    recovered, program = explained(second, *arguments)
    assert exit_code(program) == 0
    assert "checked library interface cache corrupt core" in recovered, recovered
    assert "checked library interface cache stored core " in recovered, recovered
    clean, program = explained(second, *arguments, "--no-cache")
    assert exit_code(program) == 0
    assert "checked library interface cache " not in clean, clean
    if os.name != "nt":
        external = directory / "external.ny"
        external.write_text("pub fn external_value(): i32 { 42 }\n")
        (library / "core" / "external.ny").symlink_to(external)
        core.write_text(core.read_text() + "\npub module external\n")
        second.write_text("import core.external\n"
                          "fn main(): i32 { external.external_value() - 42 }\n")
        fallback, program = explained(second, *arguments)
        assert exit_code(program) == 0
        assert "checked library interface cache ineligible core:" in fallback, fallback
        assert "using source" in fallback, fallback


def native_core_inline_identity():
    directory = support.evidence / "native-inline-identity"
    directory.mkdir()
    library = directory / "library"
    shutil.copytree(Path(__file__).resolve().parents[2] / "library" / "core",
                    library / "core")
    core = library / "core" / "module.ny"
    core.write_text(core.read_text() +
                    "\npub fn identity<T: Copy>(value: T): T { value }\n"
                    "fn forward<T: Copy>(): fn(i32): i32 { identity<i32> }\n"
                    "static mut INLINE_COUNT: i32 = 0\n"
                    "type InlineDrop { drop { unsafe { INLINE_COUNT += 10 } } }\n"
                    "@inline(always)\n"
                    "pub fn inline_pointer(): fn(i32): i32 { identity<i32> }\n"
                    "@inline(always)\n"
                    "pub fn inline_forward(): fn(i32): i32 { forward<i32>() }\n"
                    "@inline(never)\n"
                    "pub fn opaque_pointer(): fn(i32): i32 { identity<i32> }\n"
                    "@inline(always)\n"
                    "pub fn inline_increment(): i32 {\n"
                    "    unsafe { INLINE_COUNT += 1; INLINE_COUNT }\n"
                    "}\n"
                    "@inline(always)\n"
                    "pub fn inline_drop(): Unit { let value = InlineDrop() }\n"
                    "@inline(never)\n"
                    "pub fn opaque_count(): i32 { unsafe { INLINE_COUNT } }\n")
    first, second = directory / "first.ny", directory / "second.ny"
    first.write_text("fn main(): i32 { core.inline_increment() - 1 }\n")
    second.write_text(
        "fn main(): i32 {\n"
        "    let direct = core.inline_pointer()\n"
        "    let forwarded = core.inline_forward()\n"
        "    let opaque = core.opaque_pointer()\n"
        "    let instantiated: fn(i32): i32 = core.identity<i32>\n"
        "    if direct(42) != 42 || forwarded(42) != 42 { return 1 }\n"
        "    if core.intrinsics.fn_addr(direct) != "
        "core.intrinsics.fn_addr(opaque) { return 2 }\n"
        "    if core.intrinsics.fn_addr(forwarded) != "
        "core.intrinsics.fn_addr(opaque) { return 3 }\n"
        "    if core.intrinsics.fn_addr(instantiated) != "
        "core.intrinsics.fn_addr(opaque) { return 6 }\n"
        "    if core.inline_increment() != 1 || core.opaque_count() != 1 "
        "{ return 4 }\n"
        "    core.inline_drop()\n"
        "    if core.opaque_count() != 11 { return 5 }\n"
        "    0\n"
        "}\n")
    for profile in ("debug", "release"):
        arguments = ["--library-dir", library, "--profile", profile, "--standalone"]
        _, program = explained(first, *arguments)
        assert exit_code(program) == 0
        warm, program = explained(second, *arguments)
        assert "library object cache miss core " in warm, warm
        assert exit_code(program) == 0
        original = second.read_text()
        second.write_text(original + "\nfn changed(): i32 { 1 }\n")
        reused, program = explained(second, *arguments)
        assert "library object cache hit core " in reused, reused
        assert exit_code(program) == 0
        if profile == "release":
            _, program = explained(second, *arguments, "--no-cache")
            assert exit_code(program) == 0
        second.write_text(original)


def checked_alloc_std_reuse(profile="debug"):
    directory = support.evidence / "checked-libraries"
    directory.mkdir()
    library = directory / "library"
    original = Path(__file__).resolve().parents[2] / "library"
    for root in ("core", "alloc", "std"):
        shutil.copytree(original / root, library / root)
    core = library / "core" / "module.ny"
    core.write_text(core.read_text() +
                    "\npub fn reuse_dependency(value: i32): i32 { value + 1 }\n")
    for root in ("alloc", "std"):
        module = library / root / "module.ny"
        module.write_text(module.read_text() +
                          "\nfn reuse_helper(value: i32): i32 { core.reuse_dependency(value) }\n"
                          "pub const fn reuse_constant(value: i32): i32 { value + 1 }\n"
                          "pub fn reuse_generic<T: Copy>(value: T): T { value }\n"
                          "pub fn reuse_value(value: i32): i32 { reuse_helper(value) }\n")
        if root == "std":
            module.write_text(module.read_text() +
                              "pub async fn reuse_async(value: i32): i32 { value + 1 }\n")
        first, second = directory / f"{root}-first.ny", directory / f"{root}-second.ny"
        async_check = ("    if std.task.block_on(std.reuse_async(41)) != 42 { return 2 }\n"
                       if root == "std" else "")
        first.write_text(f"const VALUE: i32 = {root}.reuse_constant(20)\n"
                         f"fn main(): i32 {{\n{async_check}"
                         f"    {root}.reuse_generic({root}.reuse_value(VALUE)) - 22\n"
                         "}\n")
        second.write_text("fn consumer_only(value: i32): i32 { value }\n"
                          f"const VALUE: i32 = {root}.reuse_constant(40)\n"
                          f"fn main(): i32 {{\n"
                          f"    let wide = {root}.reuse_generic(42u64)\n"
                          "    if wide != 42u64 { return 1 }\n"
                          f"{async_check}"
                          f"    consumer_only({root}.reuse_value(VALUE)) - 42\n"
                          "}\n")
        arguments = ["--library-dir", library, "--profile", profile]
        cold, program = explained(first, *arguments)
        assert exit_code(program) == 0
        stored = re.search(
            rf"checked library interface cache stored {root} ([0-9a-f]+)", cold)
        assert stored, cold
        native_roots = ("core", "alloc", "std") if root == "std" else ("core", "alloc")
        object_keys = {}
        for native in native_roots:
            emitted = re.search(
                rf"library object cache stored {native} ([0-9a-f]+)", cold)
            assert emitted, cold
            object_keys[native] = emitted[1]
        warm, program = explained(second, *arguments)
        assert exit_code(program) == 0
        assert "cache miss" in last_cache_event(warm), warm
        cached = re.search(
            rf"checked library (?:interface cache|archive query) hit {root} ([0-9a-f]+)",
            warm)
        assert cached and cached[1] == stored[1], warm
        for native, key in object_keys.items():
            assert f"library object cache hit {native} {key}\n" in warm, warm
        if profile == "debug":
            edit(core, "value + 1", "value + 2")
            changed, program = explained(second, *arguments)
            assert exit_code(program) == 1
            assert f"checked library interface cache stored {root} " in changed, changed
            assert f"library object cache miss {root} " in changed, changed
            edit(core, "value + 2", "value + 1")
            if root == "std":
                _, program = explained(second, *arguments, "--no-cache")
                assert exit_code(program) == 0


def checked_alloc_std_release_reuse():
    checked_alloc_std_reuse("release")


def checked_native_macro_reuse():
    directory = support.evidence / "native-macros"
    library = directory / "library"
    for root in ("core", "alloc", "std"):
        module = library / root / "module.ny"
        module.parent.mkdir(parents=True)
        module.write_text("pub fn value(): i32 { 0 }\n")
    (library / "core" / "module.ny").write_text(
        "pub macro first { () => { 1 }; }\n"
        "@cfg(debug_assertions)\n"
        "pub macro second { () => { 2 }; }\n"
        "@cfg(not(debug_assertions))\n"
        "pub macro second { () => { 2 }; }\n")
    module = library / "std" / "module.ny"
    module.write_text(module.read_text() +
                      "pub import core.{first, second}\n"
                      "pub module tokens\n"
                      "macro hidden { () => { 41 }; }\n"
                      "pub macro reuse { () => { hidden!() + 1 }; }\n")
    (module.parent / "tokens.ny").write_text(
        "pub macro suffix { () => { 1 }; }\n")
    first, second = directory / "first.ny", directory / "second.ny"
    first.write_text("fn main(): i32 { std.value() + std.reuse!() + "
                     "std.tokens.suffix!() + std.first!() + std.second!() - 46 }\n")
    second.write_text("macro hidden { () => { 7 }; }\n"
                      "fn extra(value: i32): i32 { value }\n"
                      "fn main(): i32 { extra(std.value() + std.reuse!() + "
                      "std.tokens.suffix!() + std.first!() + std.second!()) - 46 }\n")
    arguments = ["--library-dir", library]
    cold, program = explained(first, *arguments)
    assert exit_code(program) == 0
    assert "checked library interface cache stored std " in cold, cold
    warm, program = explained(second, *arguments)
    assert exit_code(program) == 0
    assert "cache miss" in last_cache_event(warm), warm
    assert re.search(r"checked library (?:interface cache|archive query) hit std ",
                     warm), warm
    assert "library object cache hit std " in warm, warm


def checked_library_diagnostics():
    directory = support.evidence / "library-diagnostics"
    module = directory / "library" / "core" / "module.ny"
    module.parent.mkdir(parents=True)
    consumer = directory / "main.ny"
    consumer.write_text("fn main(): i32 { core.broken() }\n")
    arguments = ["check", consumer, "--library-dir", directory / "library"]
    for source, line, phase in (
            ("pub fn broken(): i32 { true }\n", 1, "type"),
            ("macro broken { () => { true }; }\n"
             "pub fn broken(): i32 { broken!() }\n", 2, "type"),
            ("macro unused { () => { 0 }; }\n"
             "pub fn broken(): i32 {\n"
             "    let mut value = 0\n"
             "    value\n"
             "}\n", 3, "parse"),
             ("@cfg(any(true, unknown_predicate))\n"
             "pub fn broken(): i32 { 0 }\n", 1, "attribute"),
             ("pub fn broken(): i32 { \\ }\n", 1, "lex")):
        module.write_text(source)
        clean = invoke([*arguments, "--no-cache"], expected=1)
        cached = invoke([*arguments, "--explain"], expected=1)
        prefix = module.as_posix() + f":{line}:"
        expected = [item for item in clean.splitlines() if item.startswith(prefix)]
        actual = [item for item in cached.splitlines() if item.startswith(prefix)]
        assert expected and actual == expected, (clean, cached)
        assert any(f"error[{phase}]" in item for item in actual), cached
        if phase == "parse":
            assert actual == [
                prefix + "9: error[parse]: `let mut` is not valid syntax"
            ], cached
        assert "error[metadata]" not in cached, cached
        assert "checked library interface cache stored core " not in cached, cached


def checked_constant_only_library():
    directory = support.evidence / "constant-only-library"
    library = directory / "library"
    module = library / "core" / "module.ny"
    module.parent.mkdir(parents=True)
    module.write_text("pub module char\nimport core.char as mounted_char\n")
    (module.parent / "char.ny").write_text(
        "extend char { pub const ROOT_MARK: usize = 1usize }\n")
    consumer = directory / "consumer.ny"
    consumer.write_text("import core.char as chars\n"
                        "const VALUE: usize = char.ROOT_MARK\n")
    arguments = ["--emit", "static", "--library-dir", library, "--standalone"]
    invoke(["check", consumer, *arguments, "--no-cache"])
    cold = invoke(["check", consumer, *arguments, "--explain"])
    assert "checked library interface cache stored core " in cold, cold
    warm = invoke(["check", consumer, *arguments, "--explain"])
    assert "checked library interface cache hit core " in warm, warm
    clean = invoke(["check", module, *arguments, "--no-cache"], expected=1,
                   contains="has more than one module identity")
    cached = invoke(["check", module, *arguments], expected=1)
    assert cached == clean, (clean, cached)


def native_core_object_reuse():
    directory = support.evidence / "native-core"
    directory.mkdir()
    library = directory / "library"
    shutil.copytree(Path(__file__).resolve().parents[2] / "library" / "core",
                    library / "core")
    core = library / "core" / "module.ny"
    core.write_text(core.read_text() +
                    "\npub fn native_value(unused: i32, value: i32): i32 { value + 1 }\n"
                    "pub fn native_generic<T: Copy>(value: T): T { value }\n")
    first, second = directory / "first.ny", directory / "second.ny"
    first.write_text("fn main(): i32 {\n"
                     "    core.native_generic(core.native_value(99, 41)) - 42\n"
                     "}\n")
    second.write_text("@inline(never)\n"
                      "fn stable(value: i32): i32 { core.hint.black_box(value) }\n"
                      "fn main(): i32 {\n"
                      "    let wide = core.native_generic(42u64)\n"
                      "    if wide != 42u64 { return 1 }\n"
                      "    stable(core.native_value(17, 81)) - 82\n"
                      "}\n")
    for profile in ("debug", "release"):
        arguments = ["--library-dir", library, "--profile", profile, "--standalone"]
        cold, program = explained(first, *arguments)
        assert exit_code(program) == 0
        assert "library object cache stored core " in cold, cold
        warm, program = explained(second, *arguments)
        assert exit_code(program) == 0
        assert "cache miss" in last_cache_event(warm), warm
        assert "library object cache hit core " in warm, warm
        if profile == "release":
            prefix = re.search(r"library object cache hit core ([0-9a-f]+)",
                               warm)[1]
            entry = next(path for path in cache_files("entries")
                         if path.name.startswith("pkg-" + prefix))
            malformed = b"nylon-ar-zstd" + struct.pack("<Q", 4096) + b"invalid"
            digest = hashlib.sha256(malformed).hexdigest()
            blob = support.evidence / "cache" / "blobs" / digest[:2] / digest
            blob.parent.mkdir(exist_ok=True)
            blob.write_bytes(malformed)
            entry.write_text(f"file {digest} {len(malformed)} -\n")
        edit(second, "- 82", "- 81")
        changed_root, program = explained(second, *arguments)
        assert exit_code(program) == 1
        if profile == "release":
            assert "library object cache entry corrupt, rebuilding core " in changed_root
        event = re.search(
            r"machine unit cache root reused ([0-9]+) generated ([0-9]+)",
            changed_root)
        assert event and int(event[1]) > 0 and int(event[2]) > 0, changed_root
        cached = program.read_bytes()
        _, program = explained(
            second, *arguments, "--cache-dir", support.evidence / f"independent-{profile}")
        assert exit_code(program) == 1
        assert program.read_bytes() == cached
        _, program = explained(second, *arguments, "--no-cache")
        assert exit_code(program) == 1
        edit(second, "- 81", "- 82")
        edit(core, "value + 1", "value + 2")
        changed, program = explained(second, *arguments)
        assert exit_code(program) == 1
        assert "library object cache miss core " in changed, changed
        edit(core, "value + 2", "value + 1")


def native_demand_selection():
    directory = support.evidence / "native-demand"
    library = directory / "library"
    (library / "core").mkdir(parents=True)
    module = library / "core" / "module.ny"
    module.write_text(
        "fn helper(value: i32): i32 { value * 2 }\n"
        "@inline(never)\n"
        "pub fn first(): i32 { helper(19) }\n"
        "@inline(never)\n"
        "pub fn second(): i32 { first() + 4 }\n"
        "pub fn unused(): i32 { 99 }\n")
    first, second = directory / "first.ny", directory / "second.ny"
    first.write_text("fn main(): i32 { core.first() - 38 }\n")
    second.write_text("fn main(): i32 { core.second() - 42 }\n")
    for profile in ("debug", "release"):
        arguments = ["--library-dir", library, "--profile", profile,
                     "--standalone"]
        cold, program = explained(first, *arguments)
        assert exit_code(program) == 0
        count = re.search(r"native code demand ([0-9]+) functions", cold)
        assert count and int(count[1]) == 2, cold
        extended, program = explained(second, *arguments)
        assert exit_code(program) == 0
        count = re.search(r"native code demand ([0-9]+) functions", extended)
        assert count and int(count[1]) == 3, extended
        assert "library object cache miss core " in extended, extended
        second.write_text(second.read_text() + "\nfn changed(): i32 { 1 }\n")
        reused, program = explained(second, *arguments)
        assert exit_code(program) == 0
        assert "library object cache hit core " in reused, reused
        accepted = program.read_bytes()
        edit(module, "{ 99 }", "{ true }")
        invoke(["build", first, *arguments, "-o", program], 1,
               "error[type]")
        assert program.read_bytes() == accepted
        edit(module, "{ true }", "{ 99 }")
        second.write_text("fn main(): i32 { core.second() - 42 }\n")
        prepared = invoke_result(
            ["build", first, *arguments, "--prepare-shipped-library",
             "-o", program, "--explain"])
        assert prepared.returncode == 0, prepared.stderr
        assert "library object cache stored core " in prepared.stderr, prepared.stderr
        third = directory / "third.ny"
        third.write_text("fn main(): i32 { core.unused() - 99 }\n")
        complete, program = explained(third, *arguments)
        assert exit_code(program) == 0
        assert "library object cache hit core " in complete, complete
        assert "native code demand " not in complete, complete

    module.write_text(module.read_text() +
                      '@export_name("native_demand_export")\n'
                      'pub unsafe extern "C" fn exported(): i32 { helper(21) }\n')
    exported_source = ('extern "C" {\n'
                       '    @link_name("native_demand_export")\n'
                       '    unsafe fn imported_export(): i32;\n'
                       '}\n'
                       'fn main(): i32 { core.first() + unsafe { imported_export() } - 80 }\n')
    for profile in ("debug", "release"):
        first.write_text(exported_source)
        arguments = ["--library-dir", library, "--profile", profile,
                     "--standalone"]
        exported, program = explained(first, *arguments)
        assert exit_code(program) == 0
        count = re.search(r"native code demand ([0-9]+) functions", exported)
        assert count and int(count[1]) == 3, exported
        first.write_text(exported_source + "\nfn changed(): i32 { 1 }\n")
        reused, program = explained(first, *arguments)
        assert exit_code(program) == 0
        assert "library object cache hit core " in reused, reused


def native_method_discovery():
    directory = support.evidence / "native-method-discovery"
    core = directory / "library" / "core"
    core.mkdir(parents=True)
    (core / "module.ny").write_text("pub module option\n")
    option = core / "option.ny"
    option.write_text("extend i32 {\n"
                      "    fn run(): i32 { self }\n"
                      "    pub fn from_library(): i32 { self }\n"
                      "}\n")
    source = directory / "main.ny"
    source.write_text("type Step { pub value: i32 }\n"
                      "extend Step { pub fn apply(): i32 { self.value } }\n"
                      "module local_math { pub fn run(x: i32): i32 { x } }\n"
                      "fn main(): i32 { local_math.run(Step(42).apply()) - 42 }\n")
    arguments = ["--library-dir", core.parent, "--standalone",
                 "--profile", "release"]
    qualified = directory / "qualified.ny"
    qualified.write_text(
        "module arithmetic { pub fn from_library(x: i32): i32 { x } }\n"
        "import arithmetic as math\n"
        "fn main(): i32 { math.from_library(42) - 42 }\n")
    without_core, program = explained(qualified, *arguments)
    assert exit_code(program) == 0
    assert "checked library interface cache " not in without_core, without_core
    cold, program = explained(source, *arguments)
    assert exit_code(program) == 0
    assert "checked library interface cache " not in cold, cold
    edit(source, "Step(42)", "Step(43)")
    warm, program = explained(source, *arguments)
    assert exit_code(program) == 1
    assert "builtin method index cache hit " in warm, warm
    assert "checked library interface cache " not in warm, warm
    option.write_text(option.read_text() +
                      "extend i32 { pub fn added_method(): i32 { self } }\n")
    invalidated, program = explained(source, *arguments)
    assert exit_code(program) == 1
    assert "cache miss" in last_cache_event(invalidated), invalidated
    assert "builtin method index cache hit " not in invalidated, invalidated
    source.write_text("fn main(): i32 { (42i32).added_method() - 42 }\n")
    changed, program = explained(source, *arguments)
    assert exit_code(program) == 0
    assert "builtin method index cache hit " in changed, changed
    assert "checked library interface cache stored core " in changed, changed
    edit(source, "- 42", "- 41")
    reused, program = explained(source, *arguments)
    assert exit_code(program) == 1
    assert "builtin method index cache hit " in reused, reused
    assert "checked library interface cache hit core " in reused, reused
    invoke(["check", source, *arguments, "--no-cache"])
    qualified.write_text(
        "module arithmetic { pub fn from_library(x: i32): i32 { x } }\n"
        "import arithmetic as math\n"
        "fn main(): i32 { let math = 42i32; math.from_library() - 42 }\n")
    shadowed, program = explained(qualified, *arguments)
    assert exit_code(program) == 0
    assert "checked library interface cache hit core " in shadowed, shadowed
    source.write_text("module local_math { pub fn run(x: i32): i32 { x } }\n"
                      "fn main(): i32 { local_math.run(42) - 42 }\n")
    private_collision, program = explained(source, *arguments)
    assert exit_code(program) == 0
    assert "checked library interface cache " not in private_collision, private_collision


def bundled_native_linker():
    if not sys.platform.startswith("linux"):
        return
    cxx = os.environ.get("CXX") or shutil.which("clang++")
    assert cxx, "the pinned Clang C++ linker must be on PATH or CXX"
    triple = processes.run([cxx, "-dumpmachine"], check=True, text=True,
                           capture_output=True).stdout.strip()
    directory = support.evidence / "bundled-linker"
    library = directory / "library" / "core"
    library.mkdir(parents=True)
    (library / "module.ny").write_text("pub fn value(): i32 { 21 }\n")
    source = directory / "main.ny"
    source.write_text("fn main(): i32 { core.value() - 21 }\n")
    shadow = directory / (triple + "-ld.lld")
    shadow.write_text("#!/bin/sh\n"
                      "echo unexpected-ambient-linker >&2\n"
                      "exit 86\n")
    shadow.chmod(0o700)
    custom = directory / "custom-cc"
    custom.write_text("#!/usr/bin/env python3\nimport os, sys\n"
                      f"os.execvp({cxx!r}, [{cxx!r}, *sys.argv[1:]])\n")
    custom.chmod(0o700)
    previous = os.environ.get("PATH")
    override = os.environ.pop("CCC_OVERRIDE_OPTIONS", None)
    os.environ["PATH"] = os.pathsep.join(filter(None, (str(directory), previous)))
    try:
        flags = ["--library-dir", library.parent, "--standalone", "--no-cache"]
        build_and_run(source, *flags)
        output = support.evidence / "out.bin"
        original = output.read_bytes()
        os.environ["CCC_OVERRIDE_OPTIONS"] = ""
        build_and_run(source, *flags)
        assert output.read_bytes() == original
        os.environ["CCC_OVERRIDE_OPTIONS"] = "+-Wl,--nylon-invalid-link-option"
        invoke(["build", source, "-o", output, *flags], 1,
               ["--nylon-invalid-link-option", "error[link]"])
        assert output.read_bytes() == original
        del os.environ["CCC_OVERRIDE_OPTIONS"]
        invoke(["build", source, "-o", output, *flags, "--cc", custom], 1,
               ["unexpected-ambient-linker", "error[link]"])
        assert output.read_bytes() == original
    finally:
        if override is None:
            os.environ.pop("CCC_OVERRIDE_OPTIONS", None)
        else:
            os.environ["CCC_OVERRIDE_OPTIONS"] = override
        if previous is None:
            os.environ.pop("PATH", None)
        else:
            os.environ["PATH"] = previous


def linked_archive_changes_invalidate_executable():
    if os.name == "nt":
        return
    cxx = os.environ.get("CXX") or shutil.which("clang++")
    archiver = shutil.which("llvm-ar")
    assert cxx and archiver, "the pinned Clang and llvm-ar must be on PATH"
    directory = support.evidence / "native-link"
    directory.mkdir()
    native = directory / "probe.c"
    obj = directory / "probe.o"
    archive = directory / "libnylon_cache_probe.a"
    source = directory / "main.ny"
    source.write_text('@link("nylon_cache_probe")\n'
                      'extern "C" fn probe(): i32;\n'
                      'fn main(): i32 { unsafe { probe() } }\n')
    previous = os.environ.get("LIBRARY_PATH")
    os.environ["LIBRARY_PATH"] = os.pathsep.join(
        filter(None, (str(directory), previous)))
    try:
        for expected in (1, 2):
            native.write_text(f"int probe(void) {{ return {expected}; }}\n")
            processes.run([cxx, "-x", "c", "-c", str(native), "-o", str(obj)],
                          check=True)
            processes.run([archiver, "rcs", str(archive), str(obj)], check=True)
            _, program = explained(source)
            assert exit_code(program) == expected
    finally:
        if previous is None:
            os.environ.pop("LIBRARY_PATH", None)
        else:
            os.environ["LIBRARY_PATH"] = previous


def object_cache_integrity():
    app = packages("path-dependency/app")
    first, _ = explained(app)
    assert "package object cache stored" in first, first
    no_op, _ = explained(app)
    assert "cache hit" in no_op, no_op

    edit(app / "src/main.ny", "- 42", "- 41")
    root_edit, built = explained(app)
    assert "cache miss" in last_cache_event(root_edit), root_edit
    dependency_hit = next(
        line for line in root_edit.splitlines()
        if "package object cache hit" in line and "mathlib" in line)
    key_prefix = dependency_hit.rsplit(" ", 1)[-1]
    clean = support.evidence / "clean" / "out.bin"
    clean.parent.mkdir(exist_ok=True)
    invoke(["build", app, "-o", clean, "--no-cache"])
    assert built.read_bytes() == clean.read_bytes()
    assert exit_code(built) == exit_code(clean)

    # Damage that dependency object's blob. A second root-only edit misses the
    # whole-program entry but must verify and regenerate the dependency object.
    entry = next(path for path in cache_files("entries")
                 if path.name.startswith("pkg-" + key_prefix))
    blob_hash = entry.read_text().split()[1]
    blob = next(path for path in cache_files("blobs")
                if path.name == blob_hash)
    blob.chmod(0o644)
    blob.write_bytes(b"corrupted dependency object")
    edit(app / "src/main.ny", "- 41", "- 40")
    rebuilt, built = explained(app)
    assert "package object cache entry corrupt, rebuilding" in rebuilt, rebuilt
    assert "package object cache stored" in rebuilt, rebuilt
    clean_again = support.evidence / "clean-again" / "out.bin"
    clean_again.parent.mkdir(exist_ok=True)
    invoke(["build", app, "-o", clean_again, "--no-cache"])
    assert built.read_bytes() == clean_again.read_bytes()
    assert exit_code(built) == exit_code(clean_again)


def sanitizer_cache_key():
    app = packages("incremental/app")
    plain, _ = explained(app)
    assert "cache miss" in plain and "cache stored" in plain, plain
    sanitized, built = explained(app, "--sanitize", "address")
    assert "cache miss" in sanitized and "cache stored" in sanitized, sanitized
    assert exit_code(built) == 0
    reused, _ = explained(app, "--sanitize", "address")
    assert "cache hit" in reused, reused
    plain_again, _ = explained(app)
    assert "cache hit" in plain_again, plain_again
    invoke(["run", app, "--sanitize", "address"])
    invoke(["test", app, "--sanitize", "address"])


def edit_invalidation():
    app = packages("incremental/app")
    math = app / "src/math.ny"
    explained(app)
    # Comments, layout and files the program never loads are not inputs.
    edit(math, "pub fn answer", "// the answer\n\n\npub fn answer")
    text, _ = explained(app)
    assert "cache hit" in text, text
    edit(app / "src/unused.ny", "0", "1")
    text, _ = explained(app)
    assert "cache hit" in text, text
    # A token change recompiles, then reuses again.
    edit(math, "{ 42 }", "{ 40 + 2 }")
    text, built = explained(app)
    assert "cache miss" in text, text
    assert exit_code(built) == 0
    text, _ = explained(app)
    assert "cache hit" in text, text
    # A change in a dependency package invalidates the dependent build.
    path_app = packages("path-dependency/app")
    text, _ = explained(path_app)
    assert "cache miss" in text, text
    text, _ = explained(path_app, "--locked")
    assert "cache hit" in text, text
    edit(packages("path-dependency/units/src/lib.ny"), "21", "20 + 1")
    text, built = explained(path_app)
    assert "cache miss" in text, text
    assert exit_code(built) == 0


def comment_newline_invalidates_cache():
    source = support.evidence / "comment-newline.ny"
    source.write_text("fn main(): i32 { return /* comment */ 7 }\n")
    text, output = explained(source)
    assert "cache stored" in text, text
    before = output.read_bytes()
    edit(source, "/* comment */", "/* changed */")
    text = invoke(["build", source, "-o", output, "--explain"])
    assert "cache hit" in text, text
    edit(source, "/* changed */", "/* changed\n */")
    text = invoke(["build", source, "-o", output, "--explain"], 1)
    assert "cache hit" not in text, text
    assert output.read_bytes() == before


def macro_inputs_invalidate_cache():
    data = support.evidence / "included.txt"
    data.write_text("abc")
    source = support.evidence / "macro-inputs.ny"
    source.write_text('import core.text.Text\n'
                      'const DATA: read Text = include_str!("included.txt")\n'
                      'fn main(): i32 {\n'
                      '  if env!("NYLON_CACHE_FLAG") == "on" { 100 } '
                      'else { DATA.len() as i32 }\n'
                      '}\n')
    output = support.evidence / "macro-inputs"

    def build(flag):
        result = invoke_result(["build", source, "-o", output, "--explain"],
                               {"NYLON_CACHE_FLAG": flag})
        assert result.returncode == 0, result.stderr
        return last_cache_event(result.stderr), exit_code(output)

    assert build("off")[1] == 3
    event, status = build("off")
    assert "hit" in event and status == 3, (event, status)
    data.write_text("abc  ")
    event, status = build("off")
    assert "miss" in event and status == 5, (event, status)
    event, status = build("on")
    assert "miss" in event and status == 100, (event, status)


def cache_dedup_and_bound():
    app = packages("incremental/app")
    explained(app)
    explained(app, "--features", "extra")
    # Different keys that produce the same bytes share one stored blob.
    assert len(program_cache_files("entries")) == 2, cache_files("entries")
    assert len(program_cache_files("blobs")) == 1, cache_files("blobs")
    blob = program_cache_files("blobs")[0].stat().st_size
    # With a budget that holds one artifact, the least recently used goes.
    edit(app / "src/math.ny", "pub fn answer(): i32 { 42 }",
         "pub fn answer(): i32 { 42 }\npub fn zero(): i32 { 0 }")
    edit(app / "src/main.ny", "- 42 }", "- 42 + math.zero() }")
    limit = (blob * 3 // 2) // 1024 + 1
    text, built = explained(app, "--cache-limit-kib", limit)
    assert "evicted" in text and "least recently used" in text, text
    assert cache_bytes() <= limit * 1024, (cache_bytes(), limit)
    assert exit_code(built) == 0
    assert len(program_cache_files("blobs")) == 1, cache_files("blobs")
    # A budget below a single artifact keeps nothing, yet builds still work.
    edit(app / "src/main.ny", "math.zero() }", "math.zero() + 0 }")
    text, built = explained(app, "--cache-limit-kib", 1)
    assert cache_bytes() <= 1024, cache_bytes()
    assert exit_code(built) == 0


def cache_follows_live_project_builds():
    app = packages("incremental/app")
    explained(app)
    first = {path.name for path in cache_files("entries")}
    edit(app / "src/math.ny", "pub fn answer(): i32 { 42 }",
         "pub fn answer(): i32 { 42 }\npub fn zero(): i32 { 0 }")
    edit(app / "src/main.ny", "- 42 }", "- 42 + math.zero() }")
    text, _ = explained(app)
    second = {path.name for path in cache_files("entries")}
    # The build the edit replaced is no longer anyone's working set.
    assert "no live project build uses it" in text, text
    assert first - second, (first, second)
    # A project that disappears releases what only it held.
    sibling = support.evidence / "sibling"
    shutil.copytree(app, sibling)
    explained(sibling)
    both = {path.name for path in cache_files("entries")}
    assert both - second, (both, second)
    shutil.rmtree(sibling)
    edit(app / "src/main.ny", "math.zero() }", "math.zero() + 0 }")
    explained(app)
    final = {path.name for path in cache_files("entries")}
    assert not ((both - second) & final), (both, second, final)


def cache_project_budget():
    first = support.evidence / "first.ny"
    second = support.evidence / "second.ny"
    first.write_text("fn main(): i32 { 11 }\n")
    second.write_text("fn main(): i32 { 12 }\n")
    arguments = ["--emit", "object", "--explain"]
    invoke(["build", first, "-o", support.evidence / "first.o", *arguments])
    retained = {path.name for path in cache_files("entries")}
    invoke(["build", second, "-o", support.evidence / "second.o", *arguments])
    limit = (cache_bytes() + 1023) // 1024
    second.write_text("fn main(): i32 { 13 }\n")
    text = invoke(["build", second, "-o", support.evidence / "second.o", *arguments,
                   "--cache-limit-kib", limit])
    assert "no live project build uses it" in text, text
    assert retained <= {path.name for path in cache_files("entries")}
    assert cache_bytes() <= limit * 1024


def cache_corruption_and_clean():
    app = packages("incremental/app")
    explained(app)
    blob = program_cache_files("blobs")[0]
    blob.chmod(0o644)
    blob.write_bytes(b"corrupted")
    # Scratch and entry files that vanish while the store prunes have no age.
    cache = support.evidence / "cache"
    gone = [cache / "tmp" / "gone", cache_files("entries")[0].parent / "gone"]
    for link in gone:
        link.symlink_to(cache / "missing")
    text, built = explained(app)
    assert "entry corrupt" in text, text
    assert exit_code(built) == 0
    for link in gone:
        link.unlink()
    text, _ = explained(app)
    assert "cache hit" in text, text
    # `clean` reports, then empties, only a directory that is a store.
    stored = len(cache_files("entries"))
    text = invoke(["clean", "--cache-dir", cache, "--dry-run"], contains=f"would remove {stored} entries")
    assert cache.exists()
    invoke(["clean", "--cache-dir", cache], contains=f"removed {stored} entries")
    assert not cache.exists()
    text, _ = explained(app)
    assert "cache miss" in text, text
    foreign = support.evidence / "foreign"
    foreign.mkdir()
    (foreign / "keep.txt").write_text("x")
    invoke(["clean", "--cache-dir", foreign], 1, "not a nylon store")
    assert (foreign / "keep.txt").exists()


def cache_corrupt_digest_preserves_other_files():
    app = packages("incremental/app")
    first, _ = explained(app)
    prefix = last_cache_event(first).split()[-1]
    entry = next(path for path in cache_files("entries")
                 if path.name.startswith(prefix))
    sentinel = support.evidence / "sentinel0"
    sentinel.write_text("keep")
    digest = "../" + "./" * 26 + sentinel.name
    assert len(digest) == 64
    entry.write_text(f"file {digest} 4 -\n")
    text, built = explained(app)
    assert "cache entry corrupt" in text, text
    assert sentinel.read_text() == "keep"
    assert exit_code(built) == 0


def cache_publication_failure_is_reported():
    app = packages("incremental/app")
    first, _ = explained(app)
    prefix = last_cache_event(first).split()[-1]
    entry = next(path for path in cache_files("entries")
                 if path.name.startswith(prefix))
    entry.unlink()
    entry.mkdir()
    sentinel = entry / "keep"
    sentinel.write_text("keep")
    text, built = explained(app)
    assert "cache could not store" in text, text
    assert sentinel.read_text() == "keep"
    assert exit_code(built) == 0


def cache_clean_failure():
    # Permission failures must leave a recognizable, retryable store.
    if os.geteuid() == 0:
        return  # Root bypasses directory permissions.
    app = packages("incremental/app")
    explained(app)
    cache = support.evidence / "cache"
    entries = cache / "entries"
    entries.chmod(0o500)
    try:
        invoke(["clean", "--cache-dir", cache], 1, "cannot remove")
        assert (cache / "VERSION").is_file()
    finally:
        entries.chmod(0o700)
    invoke(["clean", "--cache-dir", cache])
    assert not cache.exists()


def cache_clean_preserves_sources():
    explained(packages("incremental/app"))
    cache = support.evidence / "cache"
    checkout = cache / "sources" / "git" / "retained"
    checkout.mkdir(parents=True)
    source = checkout / "keep.ny"
    source.write_text("fn retained() {}\n")
    invoke(["clean", "--cache-dir", cache])
    assert source.read_text() == "fn retained() {}\n"
    assert (cache / "VERSION").is_file()
    invoke(["clean", "--cache-dir", cache])
    assert source.is_file()


def security_output_paths():
    sentinel = support.evidence / "sentinel.txt"
    sentinel.write_text("keep")
    source = support.evidence / "format.ny"
    source.write_text("fn main():i32{0}\n")
    temporary = Path(str(source) + ".nylon-fmt.tmp")
    temporary.symlink_to(sentinel)
    invoke(["fmt", source])
    assert sentinel.read_text() == "keep"
    assert temporary.is_symlink()

    output = support.evidence / "docs"
    output.mkdir()
    (output / "index.html").symlink_to(sentinel)
    invoke(["doc", source, "-o", output])
    assert sentinel.read_text() == "keep"
    assert not (output / "index.html").is_symlink()

    linked = support.evidence / "linked-docs"
    linked.symlink_to(output, target_is_directory=True)
    invoke(["doc", source, "-o", linked], 1, "contains a symlink")

    app = packages("build-script/app")
    target = app / "build"
    target.symlink_to(output, target_is_directory=True)
    invoke(["clean", app], 1, "package target is a symlink")
    assert sentinel.read_text() == "keep"


def cache_compiler_identity():
    if sys.platform != "linux":
        return
    compiler = support.evidence / "compiler-copy"
    shutil.copy2(support.nylon, compiler)
    with compiler.open("ab") as stream:
        stream.write(b"A")
    environment = {**os.environ, "NYLON_CACHE_DIR": str(support.evidence / "cache")}
    arguments = [str(compiler), "build", str(packages("incremental/app")),
                 "-o", str(support.evidence / "identity.bin"), "--explain", "--standalone"]

    def build():
        result = processes.run(arguments, text=True, capture_output=True, env=environment)
        assert result.returncode == 0, result.stderr
        return result.stderr

    assert "cache miss" in last_cache_event(build())
    assert "cache hit" in last_cache_event(build())
    relocated = support.evidence / "compiler-relocated"
    shutil.copy2(compiler, relocated)
    arguments[0] = str(relocated)
    assert "cache hit" in last_cache_event(build())
    arguments[0] = str(compiler)
    image = compiler.read_bytes()
    wide = image[4] == 2
    order = "<" if image[5] == 1 else ">"
    word = order + ("Q" if wide else "I")
    phoff = struct.unpack_from(word, image, 32 if wide else 28)[0]
    stride, count = struct.unpack_from(order + "HH", image, 54 if wide else 42)
    identity = None
    for index in range(count):
        entry = phoff + index * stride
        if struct.unpack_from(order + "I", image, entry)[0] != 4:
            continue
        offset = struct.unpack_from(word, image, entry + (8 if wide else 4))[0]
        size = struct.unpack_from(word, image, entry + (32 if wide else 16))[0]
        end = offset + size
        while offset + 12 <= end:
            names, payload, kind = struct.unpack_from(order + "III", image, offset)
            name = image[offset + 12:offset + 12 + names]
            value = (offset + 12 + names + 3) & ~3
            if kind == 3 and name == b"GNU\0" and payload:
                identity = (offset, value)
                break
            offset = (value + payload + 3) & ~3
        if identity:
            break
    assert identity is not None, "compiler has no linker build ID"
    stamp = compiler.stat()
    with compiler.open("r+b") as stream:
        stream.seek(-1, 2)
        stream.write(b"B")
    os.utime(compiler, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
    assert "cache hit" in last_cache_event(build())
    with compiler.open("r+b") as stream:
        stream.seek(identity[1])
        stream.write(bytes([image[identity[1]] ^ 1]))
    os.utime(compiler, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
    assert "cache miss" in last_cache_event(build())
    assert "cache hit" in last_cache_event(build())
    with compiler.open("r+b") as stream:
        stream.seek(identity[0] + 8)
        stream.write(struct.pack(order + "I", 0))
    assert "cache miss" in last_cache_event(build())
    assert "cache hit" in last_cache_event(build())
    with compiler.open("r+b") as stream:
        stream.seek(-1, 2)
        stream.write(b"C")
    os.utime(compiler, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
    assert "cache miss" in last_cache_event(build())
    shutil.copy2(compiler, relocated)
    arguments[0] = str(relocated)
    assert "cache hit" in last_cache_event(build())


def build_script():
    app = packages("build-script/app")
    text, built = explained(app)
    assert "rerun (no reproducible record)" in text, text
    assert exit_code(built) == 0, "generated module, feature or script output"
    text, built = explained(app)
    assert "reused (declared reproducible" in text, text
    assert "cache hit" in last_cache_event(text), text
    assert exit_code(built) == 0
    # A changed declared input reruns the script; unchanged generated tokens
    # still reuse the compiled program.
    edit(app / "spec.txt", "}\n", "} // annotated\n")
    text, built = explained(app)
    assert "rerun (input 'spec.txt' changed)" in text, text
    assert "cache hit" in last_cache_event(text), text
    edit(app / "spec.txt", "{ 7 }", "{ 3 + 4 }")
    text, built = explained(app)
    assert "cache miss" in last_cache_event(text), text
    assert exit_code(built) == 0
    # `clean PACKAGE` removes the generated outputs too.
    assert (app / "build/nylon/out/generated.ny").exists()
    invoke(["clean", app])
    assert not (app / "build/nylon").exists()


def build_script_untracked_inputs():
    app = packages("build-script/app")
    script = app / "build.ny"
    edit(script, '    std.io.print("nylon:reproducible\\n")\n', "")
    for _ in range(2):
        text, built = explained(app)
        assert "rerun (no reproducible record)" in text, text
        assert exit_code(built) == 0
    edit(script, '    0\n}', '    std.io.print("nylon:bogus=1\\n")\n    0\n}')
    explained(app, expected=1, contains="unknown or malformed declaration")


def tool_input_observation_errors():
    if os.name != "posix":
        print("SKIP tool_input_observation_errors: POSIX symlink errors")
        return
    observed = support.evidence / "observed"
    observed.mkdir()
    link = observed / "loop"
    link.symlink_to(link.name)
    app = packages("build-script/app")
    edit(app / "build.ny", 'nylon:rerun-if-changed=spec.txt',
         f'nylon:rerun-if-changed=spec.txt\\nnylon:rerun-if-changed={observed}')
    for _ in range(2):
        explained(app, expected=1, contains=["error[build]", str(link)])
    link.unlink()
    text, binary = explained(app)
    assert exit_code(binary) == 0
    link.symlink_to(link.name)
    explained(app, expected=1, contains=["error[build]", str(link)])
    link.unlink()
    unreadable = Path(os.sep) / "proc" / "self" / "mem"
    if unreadable.exists():
        link.symlink_to(unreadable)
        explained(app, expected=1, contains=["error[build]",
                                            "cannot read observed file"])
        link.unlink()
    app = packages("proc-macro/app")
    macro = packages("proc-macro/genfn/macros/make_fn.ny")
    edit(macro, 'try std.macros.depends_on_file("spec.txt")',
         f'try std.macros.depends_on_file("{observed}")')
    text, binary = explained(app)
    assert exit_code(binary) == 0
    link.symlink_to(link.name)
    for _ in range(2):
        explained(app, expected=1, contains=["error[macro]", str(link)])


def procedural_macro():
    app = packages("proc-macro/app")
    macro = packages("proc-macro/genfn")
    # The macro program generates `answer`; main returns answer() - 41.
    text, built = explained(app)
    assert "procedural macro 'make_fn!': rerun (no reproducible record)" in text, text
    assert exit_code(built) == 0
    text, built = explained(app)
    assert "procedural macro 'make_fn!': reused (declared reproducible" in text, text
    assert "cache hit" in last_cache_event(text), text
    assert exit_code(built) == 0
    # Changing a declared external input reruns the program and changes the
    # expansion, so the compiled output must not be reused.
    edit(macro / "spec.txt", "41", "42")
    text, built = explained(app)
    assert "procedural macro 'make_fn!': rerun (input 'spec.txt' changed)" in text, text
    assert "cache miss" in last_cache_event(text), text
    assert exit_code(built) == 1


def procedural_macro_failure():
    app = packages("proc-macro/app")
    # A failure the program reports is a diagnostic at the invocation.
    (app / "src/main.ny").write_text("make_fn!()\n\nfn main(): i32 { 0 }\n")
    explained(app, expected=1,
              contains=["error[macro]", "procedural macro 'make_fn!': make_fn! "
                        "expects the name of the function"])
    # An unsupported API major version is rejected before any program runs.
    edit(packages("proc-macro/genfn/nylon.pkg"), "api: 1", "api: 2")
    explained(app, expected=1,
              contains="unsupported macro API major version 2")

def native_current_host_tools():
    app = packages("build-script/app")
    invoke(["check", app])
    edit(app / "build.ny", 'nylon:feature=generated',
         'nylon:unknown=value')
    invoke(["check", app], 1, ["error[build]", "unknown or malformed declaration"])
    app = packages("proc-macro/app")
    invoke(["check", app])
    (app / "src/main.ny").write_text("make_fn!()\n\nfn main(): i32 { 0 }\n")
    invoke(["check", app], 1, ["error[macro]", "main.ny:1:",
                                "procedural macro 'make_fn!': make_fn! expects the name of the function"])


def public_declarative_macro_dependency():
    app = packages("declarative-macro/app")
    dependency = packages("declarative-macro/units")
    (app / "src").mkdir(parents=True)
    (dependency / "src").mkdir(parents=True)
    (app / "nylon.pkg").write_text(
        'name: "macro-app"\nversion: "0.1.0"\n'
        'dependencies { units { path: "../units", features: ["enabled"] } }\n')
    (dependency / "nylon.pkg").write_text(
        'name: "units"\nversion: "0.1.0"\nkind: "library"\n'
        'features { enabled: [] }\n')
    (app / "src/main.ny").write_text(
        "import units.value\n"
        "fn main(): i32 { value!() - 42 }\n")
    (dependency / "src/lib.ny").write_text(
        '@cfg(feature = "enabled")\n'
        "module macros {\n"
        "    pub macro value {\n"
        "        () => { 42 };\n"
        "    }\n"
        "}\n"
        '@cfg(feature = "enabled")\n'
        "pub import macros.value\n")
    build_and_run(app)


def cyclic_module_macro_definition():
    app = packages("cyclic-module-macro")
    (app / "src").mkdir(parents=True)
    (app / "nylon.pkg").write_text(
        'name: "cyclic-module-macro"\nversion: "0.1.0"\n')
    (app / "src/main.ny").write_text(
        "module first;\nmodule second;\n"
        "fn main(): i32 { first.value() - 42 }\n")
    (app / "src/first.ny").write_text(
        "import super.second\n"
        "macro make_value { () => { 42 }; }\n"
        "pub fn value(): i32 { make_value!() + second.extra() }\n")
    (app / "src/second.ny").write_text(
        "import super.first\n"
        "pub fn extra(): i32 { 0 }\n")
    build_and_run(app)


def multi_package_extension():
    app = packages("multi-package-extension/app")
    text, built = explained(app)
    assert "rerun (no reproducible record)" in text, text
    assert ("procedural macro 'make_fn!': rerun (no reproducible record)"
            in text), text
    assert exit_code(built) == 0

    text, built = explained(app)
    assert "reused (declared reproducible; inputs unchanged)" in text, text
    assert ("procedural macro 'make_fn!': reused (declared reproducible"
            in text), text
    assert "cache hit" in last_cache_event(text), text
    assert exit_code(built) == 0

    main = app / "src/main.ny"
    edit(main, "answer() - 41", "answer() - 40")
    text, built = explained(app)
    assert ("procedural macro 'make_fn!': reused (declared reproducible"
            in text), text
    assert "cache miss" in last_cache_event(text), text
    assert exit_code(built) == 1

    edit(main, "answer() - 40", "answer() - 41")
    edit(packages("multi-package-extension/mathlib/src/lib.ny"),
         "{ 7 }", "{ 8 }")
    text, built = explained(app)
    assert "cache miss" in last_cache_event(text), text
    assert exit_code(built) == 1


def type_id_survives_public_reexport():
    app = packages("type-id-reexport/app")
    build_and_run(app)


def package_options_need_package():
    source = support.evidence / "plain.ny"
    source.write_text("fn main(): i32 { 0 }\n")
    invoke(["check", source, "--locked"], 2)










def package_unit_test_sidecars_are_isolated():
    package = support.evidence / "unit-sidecars" / "app"
    dependency = support.evidence / "unit-sidecars" / "units"
    (package / "src" / "nested").mkdir(parents=True)
    (dependency / "src").mkdir(parents=True)
    (package / "nylon.pkg").write_text(
        'name: "unit-sidecars-app"\n'
        'version: "0.1.0"\n'
        'dependencies {\n'
        '    units: "../units"\n'
        '}\n')
    (dependency / "nylon.pkg").write_text(
        'name: "units"\n'
        'version: "0.1.0"\n'
        'kind: "library"\n')
    (package / "src" / "main.ny").write_text(
        "import units.value\n"
        "module nested;\n"
        "fn root_secret(): i32 { 40 }\n"
        "fn main(): i32 { value() - 42 }\n")
    (package / "src" / "nested.ny").write_text(
        "module child;\n"
        "fn parent_secret(): i32 { 40 }\n")
    (package / "src" / "nested" / "child.ny").write_text(
        "fn answer(): i32 { super.parent_secret() + 2 }\n")
    (dependency / "src" / "lib.ny").write_text(
        "pub fn value(): i32 { 42 }\n")

    root_tests = package / "tests" / "unit" / "tests.ny"
    nested_tests = package / "tests" / "unit" / "nested" / "child" / "tests.ny"
    dependency_tests = dependency / "tests" / "unit" / "tests.ny"
    for path in (root_tests, nested_tests, dependency_tests):
        path.parent.mkdir(parents=True, exist_ok=True)
    poison = "this is not valid nylon syntax\n"
    root_tests.write_text(poison)
    nested_tests.write_text(poison)
    dependency_tests.write_text(poison)
    invoke(["check", package])
    build_and_run(package)
    invoke(["test", package, "--doc"])

    root_tests.write_text(
        "import super.root_secret\n"
        "@test\n"
        "fn root_private_access() {\n"
        '    assert(root_secret() == 40, "root private access failed")\n'
        "}\n")
    nested_tests.write_text(
        "import super.answer\n"
        "@test\n"
        "fn nested_private_parent_access() {\n"
        '    assert(answer() == 42, "nested private parent access failed")\n'
        "}\n")
    invoke(["test", package], 0, [
        "running 2 tests",
        "test tests.root_private_access ... ok",
        "test nested.child.tests.nested_private_parent_access ... ok",
        "2 passed; 0 failed; 0 ignored"])
    invoke(["test", package, "--exact",
            "nested.child.tests.nested_private_parent_access"], 0, [
        "running 1 test",
        "test nested.child.tests.nested_private_parent_access ... ok",
        "1 passed; 0 failed; 0 ignored",
        "1 filtered out"])














def package_ownership():
    app = packages("package-ownership/app")
    main = app / "src/main.ny"
    positive = main.read_bytes()
    invoke(["check", app])
    try:
        for name, message in (
                ("foreign-interface-on-primitive.ny",
                 "orphan interface implementation has no local owner"),
                ("foreign-alias-is-not-local.ny",
                 "orphan interface implementation has no local owner"),
                ("foreign-reexport-is-not-local.ny",
                 "orphan interface implementation has no local owner"),
                ("foreign-unpin-declaration.ny",
                 "Unpin implementation must belong to the type's package"),
                ("foreign-negative-transferable.ny",
                 "Transferable declaration must belong to the type's package")):
            contents = (app / "cases" / name).read_bytes()
            main.write_bytes(contents)
            line, column = next(
                (number, text.index("extend") + 1)
                for number, text in enumerate(contents.decode().splitlines(), 1)
                if text.startswith(("extend ", "unsafe extend ")))
            text = invoke(["check", app], 1)
            assert re.search(
                rf"(?m)^[^\n]*main\.ny:{line}:{column}: error\[type\]: "
                + re.escape(message) + r"$", text), text
    finally:
        main.write_bytes(positive)
    invoke(["check", app])


























CASES = [check_report_gaps_continues_through_borrow_failures,
         driver_output_preserves_imports, driver_panic_rejects_other_signals,
         driver_resident_commands, driver_resident_context,
         driver_resident_cancellation,
         driver_compile_fail_requires_checking, driver_feature_backtracks,
         driver_git_host_outputs_preserve_package_paths,
         driver_host_scripts_consume_generated_context,
         host_dependency_script_uses_host_target, host_tool_contexts_keep_target_outputs_separate,
         host_script_link_libraries_invalidate_executable_cache,
         driver_docs_preserve_target_cfg, driver_rename_preserves_bindings,
         driver_conditional_pattern_rename, driver_qualified_cross_file_rename,
         driver_checked_methods_disambiguate,
         driver_generic_parameter_labels, driver_inline_doctests_keep_scope,
         driver_noop_changes_keep_checked_index, package_ownership,
         cyclic_module_macro_definition,
         path_dependency, restricted_dependency_visibility, nested_dependency_imports,
         package_name_roots_own_modules, configured_entry, nylon_version,
         standalone_entryless, library_entries, multi_output_objects, development_dependencies,
         missing_lock_locked, lock_corruption,
         registry_resolution, version_conflict, wildcard_version_bounds,
         backtracking, cycle_backtracking, lock_publication_isolated, offline, features,
         coexisting_versions, git_source, git_concurrent_output, host_target_separation,
         manifest_diagnostics, data_format, lock_structure,
         package_options_need_package, incremental_reuse, shipped_library_selector,
         checked_core_reuse,
         native_core_object_reuse, native_demand_selection,
         native_method_discovery,
         native_core_inline_identity, checked_alloc_std_reuse,
         checked_alloc_std_release_reuse,
         checked_native_macro_reuse,
         checked_library_diagnostics, checked_constant_only_library,
         bundled_native_linker, linked_archive_changes_invalidate_executable,
         object_cache_integrity,
         sanitizer_cache_key, edit_invalidation, comment_newline_invalidates_cache,
         macro_inputs_invalidate_cache,
         cache_dedup_and_bound, cache_follows_live_project_builds,
         cache_project_budget,
         cache_corruption_and_clean, cache_corrupt_digest_preserves_other_files,
         cache_publication_failure_is_reported, cache_clean_failure, cache_clean_preserves_sources,
         security_output_paths,
         cache_compiler_identity,
         build_script, build_script_untracked_inputs, tool_input_observation_errors,
         procedural_macro, procedural_macro_failure, native_current_host_tools,
         public_declarative_macro_dependency,
         multi_package_extension,
         type_id_survives_public_reexport,
         run_forwards_args_and_exit_status,
         test_reports_pass_fail_ignored_and_isolates_panics,
         test_filter_exact, package_unit_test_sidecars_are_isolated,
         harness_quoted_names, bench_reports_timing,
         fmt_normalizes_layout_only,
         doc_writes_deterministic_html,
         doc_resolves_dependency_links_and_warns, doc_standalone_warning_sources,
         doctests_run_isolated_examples,
         lint_reports_semantic_findings, lint_reports_implicit_argument_access,
         debug_info, debugger_workflow,
         language_server, language_server_imported_diagnostics,
         test_json_timeout_and_modules]

def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler", type=Path)
    parser.add_argument("evidence", type=Path)
    parser.add_argument("fixtures", type=Path)
    parser.add_argument("pattern", nargs="?")
    scheduling.arguments(parser, 4)
    parser.add_argument("--worker-case", choices=[case.__name__ for case in CASES],
                        help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    nylon, evidence, fixtures = (
        path.resolve() for path in (args.compiler, args.evidence, args.fixtures))
    if args.worker_case:
        support.nylon, support.evidence, support.fixtures = nylon, evidence, fixtures
        os.environ["NYLON_CACHE_DIR"] = str(evidence / "cache")
        return run_case(next(case for case in CASES if case.__name__ == args.worker_case))
    selected = re.compile(args.pattern) if args.pattern else None
    chosen = [case.__name__ for case in CASES
              if selected is None or selected.search(case.__name__)]
    if not chosen:
        raise ValueError("no package cases selected")
    if args.shard_count > 1:
        evidence /= f"shard-{args.shard_index}"
    chosen = scheduling.select(chosen, str, args.shard_index, args.shard_count)

    def execute(name):
        command = [sys.executable, Path(__file__).resolve(), nylon,
                   evidence / name, fixtures, "--worker-case", name]
        result = processes.run(list(map(str, command)), text=True, capture_output=True)
        return {"name": name, "command": list(map(str, command)),
                "exit_status": result.returncode,
                "stdout": result.stdout, "stderr": result.stderr}

    records = []
    for name, result, error, elapsed in scheduling.run(
            chosen, execute, evidence, args.jobs, str):
        record = result or {"name": name, "exit_status": 1, "stderr": error, "stdout": ""}
        record["elapsed_seconds"] = elapsed
        records.append(record)
        print(f"{'FAIL' if record['exit_status'] else 'PASS'} {name}")
        if record["exit_status"]:
            print(record["stdout"] + record["stderr"], file=sys.stderr)
    failed = any(record["exit_status"] for record in records)
    (evidence / "evidence.json").write_text(json.dumps({
        "status": "failed" if failed else "passed", "cases": records}, indent=2) + "\n")
    return int(failed)


def run_case(case):
    support.COMMANDS.clear()
    record = {"name": case.__name__, "status": "in_progress", "commands": support.COMMANDS}
    try:
        reset()
        os.chdir(support.evidence)
        case()
        record["status"] = "passed"
        return 0
    except Exception as error:
        record["status"] = "failed"
        record["error"] = str(error)
        print(f"FAIL {case.__name__}: {error}", file=sys.stderr)
        return 1
    finally:
        support.evidence.mkdir(parents=True, exist_ok=True)
        processes.run([str(support.nylon), "serve", "--stop"], cwd=support.evidence)
        (support.evidence / "evidence.json").write_text(json.dumps(record, indent=2) + "\n")


if __name__ == "__main__":
    sys.exit(main())
