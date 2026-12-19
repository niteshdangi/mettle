import alloc.string.{ String, from_text, new }
import alloc.vec.List
import core.convert.From
import core.iter.Iterator
import core.text.Text
import std.{ env, fs, io, path, process, sys, time }
import std.ffi.os_str_from_text
import std.io.Writer
import std.macros.format
import nylon_backend_llvm.{ OptLevel, OverflowChecks }
import nylon_editor.{ Doctest, DoctestMode, doctest_overlay, doctests, extract_docs }
import nylon_foundation.{ Phase, SOURCE_BYTES, Span }
import nylon_packages.ResolveOptions
import nylon_pipeline.{ CheckError, CheckPhase, CompileError, LoweringError, SourceFile, active_items, compile_modules, prepare_test_functions, refresh_inline_items, source_file }
import nylon_syntax.{ parse, parse_expanded }
import nylon_syntax.macros.Origin
import super.{ PackageFlags, PackageOption, check_phase_name, load_build_input, package_input, phase_name, report, report_module_error, supported_target }
import super.artifacts.{ BuildArtifact, build_llvm, remove_work_directory }
import super.build_command.create_command_directory
import super.harness
import super.inspection.write_json_text
import super.sources.PackageSources

type TestOptions {
    filters: List<List<u8>>
    exact: bool
    include_ignored: bool
    only_ignored: bool
    doc_only: bool
    json: bool
    jobs: usize
    timeout_seconds: usize?
}

type TestEntry {
    index: usize
    name: String
    ignored: bool
    should_panic: bool
    reason: List<u8>
    panic_message: List<u8>
}

copy enum TestVerdict { Passed, Failed, Terminated, Infrastructure, TimedOut }

type TestResult {
    verdict: TestVerdict
    reason: String
    output: List<u8>
    note: String
    duration: u128
    done: bool
}

type TestTarget {
    program: path.PathBuf
    harness_index: usize
    valid: bool
}

type PendingTest {
    pos: usize
    file: path.PathBuf
    started: time.Instant
    child: process.Child
}

enum TestPoll { Running, TimedOut, Exited(process.ExitStatus), StartError(io.Error), PollError(io.Error) }

enum TestOutput { Captured(List<u8>), ReadError(io.Error) }

type CollectedDoctest {
    source_index: usize
    local_index: usize
    test: Doctest
}

fn test_usage(): i32 {
    io.eprint("usage: nylon test [INPUT] [FILTER...] [--exact] [--include-ignored|--ignored] [--doc] [--jobs N] [--timeout SECONDS] [--format human|json] [build options]\n")
    2
}

fn bytes_contain(read haystack: [u8], read needle: [u8]): bool {
    if needle.is_empty() { return true }
    if haystack.len() < needle.len() { return false }
    for part in haystack.windows(needle.len()) {
        if part == needle { return true }
    }
    false
}

fn matches_test(read options: TestOptions, read name: [u8], ignored: bool): bool {
    if options.only_ignored && !ignored { return false }
    if options.filters.is_empty() { return true }
    for filter in options.filters.as_slice() {
        let bytes = filter.as_slice()
        if options.exact {
            if read name == bytes { return true }
        } else if bytes_contain(name, bytes) {
            return true
        }
    }
    false
}

fn parse_positive_usize(read bytes: [u8]): usize? {
    if bytes.is_empty() || bytes.len() > 6usize { return none }
    var value = 0usize
    for digit in bytes {
        if digit < b'0' || digit > b'9' { return none }
        value = value * 10usize + (digit - b'0') as usize
    }
    if value == 0usize { none } else { present(value) }
}

fn prepare_test_harness(mut loaded: PackageSources, debug_assertions: bool,
    quiet: bool = false): List<TestEntry>? throws io.Error {
    let functions = match take capture prepare_test_functions(mut loaded.sources, 0usize) {
        success(entries) => take entries,
        failure(error) => {
            if !quiet { let _ = try report_module_error(loaded, error.span.source as usize, error) }
            return none
        }
    }
    var generator = harness.harness(false)
    var entries = List<TestEntry>()
    for index in 0usize..functions.len() {
        let entry = read functions[index]
        if entry.bench { continue }
        generator.add(index, entry.path, entry.fallible)
        entries.push(TestEntry(index, harness.benchmark_name(entry.path), entry.ignored,
            entry.should_panic, entry.ignore_reason.as_slice().to_vec(),
            entry.panic_message.as_slice().to_vec()))
    }
    let generated = (take generator).source()
    let cutoff = source_file(loaded.sources, 0usize).bytes.len()
    if generated.as_bytes().len() > SOURCE_BYTES - cutoff {
        if !quiet { io.eprint("nylon: error[limit]: source file with generated harness must be smaller than 4 GiB [N2515]\n") }
        return none
    }
    let (original, references) = {
        let root = source_file(loaded.sources, 0usize)
        (root.bytes.as_slice().to_vec(), root.macro_references.as_slice().to_vec())
    }
    var bytes = take original
    bytes.extend_from_slice(generated.as_bytes())
    let syntax = parse_expanded(bytes.as_slice(), 0u32, loaded.root_assemblies.as_slice())
    if syntax.diagnostics.error_count != 0usize {
        if !quiet {
            io.eprint("nylon: error[internal]: cannot parse the generated test harness [N0856]\n")
            let _ = report(syntax.diagnostics)
        }
        return none
    }
    let items = match take capture active_items(bytes.as_slice(), syntax, loaded.root_features, debug_assertions) {
        success(items) => take items,
        failure(error) => {
            if !quiet { let _ = try report_module_error(loaded, 0usize, error) }
            return none
        }
    }
    let previous_bytes = {
        let current_source = mut loaded.sources[0usize]
        current_source.items = take items
        let previous = core.mem.replace(mut current_source.content,
            present(SourceFile(take bytes, take syntax, take references))).or_panic()
        take previous.bytes
    }
    if loaded.paths[0usize].expansion.origins.is_empty() {
        loaded.paths[0usize].expansion.bytes = take previous_bytes
        if cutoff > 0usize {
            loaded.paths[0usize].expansion.origins.push(Origin(0usize, Span(0u32, 0u32, cutoff as u32), none, false))
        }
    }
    let end = loaded.paths[0usize].expansion.bytes.len() as u32
    loaded.paths[0usize].expansion.origins.push(Origin(cutoff, Span(0u32, end, end), none, false))
    if let failure(error) = capture refresh_inline_items(mut loaded.sources, 0usize, loaded.root_features, debug_assertions) {
        if !quiet { let _ = try report_module_error(loaded, 0usize, error) }
        return none
    }
    if let failure(error) = take capture prepare_test_functions(mut loaded.sources, 0usize, present(cutoff as u32)) {
        if !quiet { let _ = try report_module_error(loaded, error.span.source as usize, error) }
        return none
    }
    loaded.executable = true
    present(take entries)
}

fn spawn_test(read file: path.Path, read program: path.Path, index: usize): process.Child throws io.Error {
    let stream = try fs.create(file)
    let errors = try stream.try_clone()
    var command = process.command(program.as_os_str())
    let argument = format(f"{index}")
    command.arg(os_str_from_text(harness.TEST_SELECTOR))
    command.arg(os_str_from_text(argument.as_text()))
    command.stdin(process.Stdio.Null)
    command.stdout(process.Stdio.Descriptor(sys.OwnedFd.(From<fs.File>).from(take stream)))
    command.stderr(process.Stdio.Descriptor(sys.OwnedFd.(From<fs.File>).from(take errors)))
    try command.spawn()
}

fn classify_test(read entry: TestEntry, take poll: TestPoll, take output: TestOutput,
    duration: u128): TestResult {
    let bytes = match take output {
        TestOutput.Captured(data) => take data,
        TestOutput.ReadError(read_error) => {
            let read_msg = read_error.message()
            let reason = match take poll {
                TestPoll.StartError(error) => {
                    let msg = error.message()
                    format(f"cannot start the test process: {msg}")
                },
                TestPoll.PollError(error) => {
                    let msg = error.message()
                    format(f"cannot wait for the test process: {msg}; cannot read test output: {read_msg}")
                },
                TestPoll.TimedOut => format(f"timed out; cannot read test output: {read_msg}"),
                TestPoll.Running => format(f"test process did not finish; cannot read test output: {read_msg}"),
                TestPoll.Exited(_) => format(f"cannot read test output: {read_msg}")
            }
            return TestResult(TestVerdict.Infrastructure, take reason, List<u8>(), new(), duration, true)
        }
    }
    match take poll {
        TestPoll.Running => TestResult(TestVerdict.Infrastructure, from_text("test process did not finish"), take bytes, new(), duration, true),
        TestPoll.TimedOut => TestResult(TestVerdict.TimedOut, from_text("timed out"), take bytes, new(), duration, true),
        TestPoll.StartError(error) => {
            let msg = error.message()
            TestResult(TestVerdict.Infrastructure, format(f"cannot start the test process: {msg}"), take bytes, new(), duration, true)
        },
        TestPoll.PollError(error) => {
            let msg = error.message()
            TestResult(TestVerdict.Infrastructure, format(f"cannot wait for the test process: {msg}"), take bytes, new(), duration, true)
        },
        TestPoll.Exited(exit) => {
            let signal = exit.signal()
            let code = exit.code()
            if signal.is_none(), let present(c) = code, c == harness.USAGE_STATUS {
                return TestResult(TestVerdict.Infrastructure, from_text("the harness did not know the selected test"), take bytes, new(), duration, true)
            }
            let panicked = signal.is_none() && code == present(101)
            if entry.should_panic {
                if let present(sig) = signal, sig != 6 {
                    let desc = harness.signal_description(sig)
                    let text = desc.as_text()
                    return TestResult(TestVerdict.Terminated, format(f"terminated by {text}"), take bytes, new(), duration, true)
                }
                if !(panicked || signal.is_present()) {
                    return TestResult(TestVerdict.Failed, from_text("test did not panic as declared"), take bytes, new(), duration, true)
                }
                if !entry.panic_message.is_empty() && !bytes_contain(bytes.as_slice(), entry.panic_message.as_slice()) {
                    let expected = String.from_utf8_lossy(entry.panic_message.as_slice())
                    let msg = expected.as_text()
                    return TestResult(TestVerdict.Failed, format(f"panic output does not contain \"{msg}\""), take bytes, new(), duration, true)
                }
                return TestResult(TestVerdict.Passed, new(), take bytes, new(), duration, true)
            }
            if let present(sig) = signal {
                let desc = harness.signal_description(sig)
                let text = desc.as_text()
                return TestResult(TestVerdict.Terminated, format(f"terminated by {text}"), take bytes, new(), duration, true)
            }
            if code == present(0) {
                return TestResult(TestVerdict.Passed, new(), take bytes, new(), duration, true)
            }
            if panicked {
                let reason = if bytes_contain(bytes.as_slice(), "panicked".as_bytes()) { new() } else { from_text("panicked") }
                return TestResult(TestVerdict.Failed, take reason, take bytes, new(), duration, true)
            }
            if code == present(harness.FAILURE_STATUS) {
                return TestResult(TestVerdict.Failed, from_text("returned its failure"), take bytes, new(), duration, true)
            }
            let exit_code = code.or(1)
            TestResult(TestVerdict.Terminated, format(f"exited with status {exit_code}"), take bytes, new(), duration, true)
        }
    }
}

fn json_test_event(mut out: Writer, read name: Text, read outcome: Text, duration: u128,
    read output: [u8], read message: [u8]): Unit throws io.Error {
    try out.write("{\"event\":\"test\",\"name\":\"")
    try write_json_text(mut out, name.as_bytes(), false)
    try out.write(f"\",\"outcome\":\"{outcome}\",\"duration_ns\":{duration},\"output\":\"")
    try write_json_text(mut out, output, false)
    try out.write("\",\"message\":\"")
    try write_json_text(mut out, message, false)
    try out.write("\"}\n")
}

fn outcome_name(verdict: TestVerdict): read Text from static {
    match verdict {
        TestVerdict.Passed => "passed",
        TestVerdict.Failed => "failed",
        TestVerdict.Terminated => "terminated",
        TestVerdict.Infrastructure => "infrastructure_failure",
        TestVerdict.TimedOut => "timed_out"
    }
}

fn verdict_label(verdict: TestVerdict): read Text from static {
    match verdict {
        TestVerdict.Passed => "ok",
        TestVerdict.Failed => "FAILED",
        TestVerdict.Terminated => "TERMINATED",
        TestVerdict.TimedOut => "TIMED OUT",
        TestVerdict.Infrastructure => "ERROR"
    }
}

fn run_selected_tests(read options: TestOptions, read directory: path.Path,
    read entries: List<TestEntry>, read targets: List<TestTarget>,
    read selected: List<usize>, mut results: List<TestResult?>): Unit throws io.Error {
    let workers = if options.jobs < 1usize { 1usize } else { options.jobs }
    var active = List<PendingTest>()
    var next_pos = 0usize
    while next_pos < selected.len() || !active.is_empty() {
        while active.len() < workers && next_pos < selected.len() {
            let pos = next_pos
            next_pos += 1usize
            let entry_index = selected[pos]
            if let present(existing) = results[entry_index].as_view(), existing.done { continue }
            let entry = read entries[entry_index]
            if entry.ignored && !options.include_ignored && !options.only_ignored { continue }
            let target = read targets[entry_index]
            if !target.valid { continue }
            let filename = format(f"test-output-{entry_index}.txt")
            let file = directory.join(filename.as_text())
            let started = time.now()
            match take capture spawn_test(file.as_path(), target.program.as_path(), target.harness_index) {
                success(child) => active.push(PendingTest(entry_index, take file, started, take child)),
                failure(error) => {
                    let result = classify_test(entry, TestPoll.StartError(take error), TestOutput.Captured(List<u8>()), started.elapsed().as_nanos())
                    let _ = core.mem.replace(mut results[entry_index], present(take result))
                }
            }
        }
        var progressed = false
        var i = 0usize
        while i < active.len() {
            var poll = match take capture active[i].child.try_wait() {
                success(present(exit)) => TestPoll.Exited(exit),
                success(none) => TestPoll.Running,
                failure(error) => TestPoll.PollError(take error)
            }
            if let TestPoll.Running = poll, let present(limit) = options.timeout_seconds {
                if active[i].started.elapsed().as_secs() >= limit as u64 {
                    let _ = capture active[i].child.kill()
                    let _ = capture active[i].child.wait()
                    poll = TestPoll.TimedOut
                }
            }
            if let TestPoll.Running = poll {
                i += 1usize
            } else {
                let item = active.remove(i)
                let duration = item.started.elapsed().as_nanos()
                let output = match take capture fs.read_bytes(item.file.as_path()) {
                    success(data) => TestOutput.Captured(take data),
                    failure(error) => TestOutput.ReadError(take error)
                }
                let result = classify_test(read entries[item.pos], take poll, take output, duration)
                let _ = core.mem.replace(mut results[item.pos], present(take result))
                progressed = true
            }
        }
        if !progressed && !active.is_empty() {
            time.sleep(time.from_millis(5u64))
        }
    }
}

fn report_test_suite(read suite: Text, read entries: List<TestEntry>,
    read selected: List<usize>, read results: List<TestResult?>,
    filtered: usize, json: bool, include_ignored: bool, only_ignored: bool): bool throws io.Error {
    var out = io.buf_writer(io.stdout())
    let total = selected.len()
    if json {
        try out.write(f"{{\"event\":\"suite\",\"name\":\"{suite}\",\"total\":{total},\"filtered\":{filtered}}}\n")
    } else {
        let suffix = if total == 1usize { "test" } else { "tests" }
        try out.write_line(f"running {total} {suffix}")
    }
    var passed = 0usize
    var failed = 0usize
    var ignored = 0usize
    var terminated = 0usize
    var infrastructure = 0usize
    var timed_out = 0usize
    for index in selected.as_slice() {
        let entry = read entries[index]
        let name = entry.name.as_text()
        if entry.ignored && !include_ignored && !only_ignored {
            ignored += 1usize
            if json {
                try json_test_event(mut out, name, "ignored", 0u128, b"", entry.reason.as_slice())
            } else {
                try out.write(f"test {name} ... ignored")
                if !entry.reason.is_empty() {
                    try out.write(", ")
                    try out.write_all(entry.reason.as_slice())
                }
                try out.write("\n")
            }
            continue
        }
        let present(result) = results[index].as_view() else {
            infrastructure += 1usize
            if json {
                try json_test_event(mut out, name, "infrastructure_failure", 0u128, b"", b"missing test result")
            } else {
                try out.write_line(f"test {name} ... ERROR")
            }
            continue
        }
        match result.verdict {
            TestVerdict.Passed => { passed += 1usize },
            TestVerdict.Failed => { failed += 1usize },
            TestVerdict.Terminated => { terminated += 1usize },
            TestVerdict.Infrastructure => { infrastructure += 1usize },
            TestVerdict.TimedOut => { timed_out += 1usize }
        }
        if json {
            let message = if result.reason.is_empty() { result.note.as_bytes() } else { result.reason.as_bytes() }
            try json_test_event(mut out, name, outcome_name(result.verdict), result.duration,
                result.output.as_slice(), message)
        } else {
            let vlabel = verdict_label(result.verdict)
            try out.write(f"test {name} ... {vlabel}")
            if !result.note.is_empty() {
                let note = result.note.as_text()
                try out.write(f", {note}")
            }
            try out.write("\n")
        }
    }
    let good = failed + terminated + infrastructure + timed_out == 0usize
    if json {
        try out.write(f"{{\"event\":\"summary\",\"passed\":{passed},\"failed\":{failed},\"ignored\":{ignored},\"terminated\":{terminated},\"infrastructure_failures\":{infrastructure},\"timed_out\":{timed_out},\"filtered\":{filtered}}}\n")
        try out.flush()
        return good
    }
    var printed_header = false
    for index in selected.as_slice() {
        let entry = read entries[index]
        if entry.ignored && !include_ignored && !only_ignored { continue }
        let present(result) = results[index].as_view() else { continue }
        if let TestVerdict.Passed = result.verdict { continue }
        if !printed_header {
            try out.write("\nfailures:\n")
            printed_header = true
        }
        let name = entry.name.as_text()
        try out.write_line(f"---- {name} ----")
        if !result.reason.is_empty() {
            let reason = result.reason.as_text()
            try out.write_line(f"{reason}")
        }
        if !result.output.is_empty() {
            try out.write_all(result.output.as_slice())
            if result.output[result.output.len() - 1usize] != b'\n' { try out.write("\n") }
        }
    }
    let summary_verdict = if good { "ok" } else { "FAILED" }
    try out.write_line(f"\ntest result: {summary_verdict}. {passed} passed; {failed} failed; {ignored} ignored; {terminated} terminated; {infrastructure} infrastructure failures; {timed_out} timed out; {filtered} filtered out")
    try out.flush()
    good
}

fn doctest_page_name(read loaded: PackageSources, index: usize): List<u8> {
    var parts = List<List<u8>>()
    var current = present(index)
    while let present(node_index) = current {
        let parent = loaded.sources[node_index].parent
        if let present(parent_index) = parent {
            var keys = loaded.sources[parent_index].modules.keys()
            while let present(k) = keys.next() {
                if loaded.sources[parent_index].modules.get(k).or_panic().index == node_index {
                    parts.push(k.as_slice().to_vec())
                    break
                }
            }
        }
        current = parent
    }
    parts.reverse()
    if parts.is_empty() {
        if let present(stem) = loaded.paths[index].source.file_stem() {
            return stem.as_bytes().to_vec()
        }
        return b"main".to_vec()
    }
    var out = List<u8>()
    for i in 0usize..parts.len() {
        if i != 0usize { out.push(b'.') }
        out.extend_from_slice(parts[i].as_slice())
    }
    out
}

fn doctest_harness_name(read loaded: PackageSources, source_index: usize, local_index: usize): String {
    var out = new()
    if source_index != 0usize {
        let prefix = doctest_page_name(loaded, source_index)
        out.push_str(core.text.from_utf8(prefix.as_slice()).or_panic())
        out.push('.')
    }
    out.push_str("__doctest_")
    out.push_str(format(f"{local_index}").as_text())
    out
}

fn apply_doctest_overlays(mut loaded: PackageSources, read by_file: List<(usize, List<Doctest>, List<usize>)>,
    debug_assertions: bool): (read Text from static, bool)? {
    for (source_index, file_tests, picks) in by_file.as_slice() {
        if picks.is_empty() { continue }
        let original = if !loaded.paths[source_index].expansion.bytes.is_empty() {
            loaded.paths[source_index].expansion.bytes.as_slice()
        } else {
            source_file(loaded.sources, source_index).bytes.as_slice()
        }
        let overlaid = doctest_overlay(original, file_tests, picks.as_slice())
        let parsed = parse(overlaid.as_slice(), source_index as u32)
        if parsed.diagnostics.error_count != 0usize {
            let phase_text = if !parsed.diagnostics.issues.is_empty() {
                phase_name(parsed.diagnostics.issues[0usize].phase)
            } else { "parse" }
            return present((phase_text, false))
        }
        let items = match take capture active_items(overlaid.as_slice(), parsed, loaded.root_features, debug_assertions) {
            success(items) => take items,
            failure(error) => { return present((check_phase_name(error.phase), check_phase_is_checking(error.phase))) }
        }
        let current_source = mut loaded.sources[source_index]
        current_source.items = take items
        current_source.content = present(SourceFile(take overlaid, take parsed, List<(u32, usize)>()))
        loaded.paths[source_index].expansion.bytes.clear()
        loaded.paths[source_index].expansion.origins.clear()
        if let failure(error) = capture refresh_inline_items(mut loaded.sources, source_index, loaded.root_features, debug_assertions) {
            return present((check_phase_name(error.phase), check_phase_is_checking(error.phase)))
        }
    }
    none
}

fn check_phase_is_checking(phase: CheckPhase): bool {
    match phase {
        CheckPhase.Feature | CheckPhase.Lex | CheckPhase.Parse | CheckPhase.Macro | CheckPhase.Limit => false,
        _ => true
    }
}

fn judge_phase(read expected_phase: [u8], read phase_name_text: Text, is_checking: bool, is_infra: bool): TestResult {
    let matched = if expected_phase.is_empty() { is_checking } else { phase_name_text.as_bytes() == expected_phase }
    if !is_infra && matched {
        return TestResult(TestVerdict.Passed, new(), List<u8>(), from_text("failed to compile as declared"), 0u128, true)
    }
    let reason = if expected_phase.is_empty() {
        from_text("the example does not fail in the expected phase (not lex, parse or feature)")
    } else {
        let wanted = String.from_utf8_lossy(expected_phase)
        let w = wanted.as_text()
        format(f"the example does not fail in the expected phase ({w})")
    }
    TestResult(TestVerdict.Failed, take reason, List<u8>(), new(), 0u128, true)
}

fn judge_compile_fail(read expected_phase: [u8], error: CompileError): TestResult {
    let (phase_name_text, is_checking, is_infra) = match error {
        CompileError.Check(err) => (check_phase_name(err.phase), check_phase_is_checking(err.phase), false),
        CompileError.Lower(LoweringError.Unsupported(_, _)) => ("feature", false, false),
        CompileError.Lower(LoweringError.Uninitialized(_, _)) => ("ownership", true, false),
        CompileError.Lower(LoweringError.Borrow(_, _, _)) => ("ownership", true, false),
        CompileError.Lower(LoweringError.BorrowGap(_)) => ("feature", false, false),
        CompileError.Lower(_) => ("internal", false, true)
    }
    judge_phase(expected_phase, phase_name_text, is_checking, is_infra)
}

fn run_doctests(read source: path.Path, read entry_name: Text, read pkg_options: ResolveOptions,
    read library_dir: path.Path, debug_assertions: bool, checks: OverflowChecks,
    opt: OptLevel, read clang: path.Path, read requested: TestOptions,
    read input_display: path.Path): i32 throws io.Error {
    let present(base_loaded) = take try load_build_input(source, entry_name, pkg_options, library_dir, debug_assertions, true) else {
        return 1
    }
    var file_doctests = List<(usize, List<Doctest>)>()
    var collected = List<CollectedDoctest>()
    for i in 0usize..base_loaded.sources.len() {
        if base_loaded.sources[i].package_index != 0usize || base_loaded.sources[i].file != i { continue }
        if base_loaded.paths[i].source.as_os_str().is_empty() { continue }
        let bytes = if !base_loaded.paths[i].expansion.bytes.is_empty() {
            base_loaded.paths[i].expansion.bytes.as_slice()
        } else {
            source_file(base_loaded.sources, i).bytes.as_slice()
        }
        let page = match take capture extract_docs(bytes, i as u32, true) {
            success(p) => take p,
            failure(_) => { continue }
        }
        let page_name = doctest_page_name(base_loaded, i)
        let list = doctests(page, page_name.as_slice())
        if list.is_empty() { continue }
        for local_idx in 0usize..list.len() {
            let dt = read list[local_idx]
            let cloned = Doctest(dt.mode, dt.phase.as_slice().to_vec(), dt.insertion, dt.line,
                dt.name.as_slice().to_vec(), dt.code.as_slice().to_vec())
            collected.push(CollectedDoctest(i, local_idx, take cloned))
        }
        file_doctests.push((i, take list))
    }
    var doc_options = TestOptions(requested.filters.as_slice().to_vec(), requested.exact, false, false,
        requested.doc_only, requested.json, requested.jobs, requested.timeout_seconds)
    var entries = List<TestEntry>()
    var selected = List<usize>()
    var filtered = 0usize
    for idx in 0usize..collected.len() {
        let item = read collected[idx]
        let ignored = if let DoctestMode.Ignore = item.test.mode { true } else { false }
        let should_panic = if let DoctestMode.ShouldPanic = item.test.mode { true } else { false }
        let name = String.from_utf8_lossy(item.test.name.as_slice())
        entries.push(TestEntry(idx, take name, ignored, should_panic, List<u8>(), List<u8>()))
        if matches_test(doc_options, entries[idx].name.as_bytes(), ignored) {
            selected.push(idx)
        } else {
            filtered += 1usize
        }
    }
    if collected.is_empty() {
        if !requested.json || !requested.doc_only { return 0 }
        let empty_results = List<TestResult?>()
        return if try report_test_suite("doctest", entries, selected, empty_results, filtered,
            requested.json, false, false) { 0 } else { 1 }
    }
    if !requested.json {
        var header_out = io.buf_writer(io.stdout())
        try header_out.write("\nDoc-tests ")
        try header_out.write_path(input_display)
        try header_out.write("\n")
        try header_out.flush()
    }
    let present(temporary) = take create_command_directory() else { return 1 }
    var results = List<TestResult?>()
    var targets = List<TestTarget>()
    for _ in 0usize..entries.len() {
        results.push(none)
        targets.push(TestTarget(path.PathBuf.new(), 0usize, false))
    }
    var built = List<usize>()
    for idx in selected.as_slice() {
        let item = read collected[idx]
        if let DoctestMode.Ignore = item.test.mode { continue }
        if let DoctestMode.CompileFail = item.test.mode {
            let started = time.now()
            var loaded = match take try load_build_input(source, entry_name, pkg_options, library_dir, debug_assertions, true) {
                present(l) => take l,
                none => {
                    let _ = core.mem.replace(mut results[idx], present(TestResult(TestVerdict.Infrastructure,
                        from_text("cannot reload package sources"), List<u8>(), new(), started.elapsed().as_nanos(), true)))
                    continue
                }
            }
            var by_file = List<(usize, List<Doctest>, List<usize>)>()
            for (src_idx, list) in file_doctests.as_slice() {
                if src_idx == item.source_index {
                    var copy_list = List<Doctest>()
                    for dt in list.as_slice() {
                        copy_list.push(Doctest(dt.mode, dt.phase.as_slice().to_vec(), dt.insertion, dt.line,
                            dt.name.as_slice().to_vec(), dt.code.as_slice().to_vec()))
                    }
                    by_file.push((src_idx, take copy_list, alloc.vec.from_array([item.local_index])))
                }
            }
            if let present((phase_text, is_checking)) = apply_doctest_overlays(mut loaded, by_file, debug_assertions) {
                var res = judge_phase(item.test.phase.as_slice(), phase_text, is_checking, false)
                res.duration = started.elapsed().as_nanos()
                let _ = core.mem.replace(mut results[idx], present(take res))
                continue
            }
            if let present(_) = take try prepare_test_harness(mut loaded, debug_assertions, true) {
                match take capture compile_modules(loaded.sources, loaded.mounts, loaded.executable, loaded.libraries) {
                    success(_) => {
                        let res = TestResult(TestVerdict.Failed, from_text("the example compiled but is marked compile_fail"),
                            List<u8>(), new(), started.elapsed().as_nanos(), true)
                        let _ = core.mem.replace(mut results[idx], present(take res))
                    },
                    failure(error) => {
                        var res = judge_compile_fail(item.test.phase.as_slice(), error)
                        res.duration = started.elapsed().as_nanos()
                        let _ = core.mem.replace(mut results[idx], present(take res))
                    }
                }
            } else {
                let res = TestResult(TestVerdict.Failed, from_text("the example does not fail in the expected phase"),
                    List<u8>(), new(), started.elapsed().as_nanos(), true)
                let _ = core.mem.replace(mut results[idx], present(take res))
            }
        } else {
            built.push(idx)
        }
    }
    if !built.is_empty() {
        var combined_ok = false
        let combined_program = temporary.join("doctests")
        var combined_entries = List<TestEntry>()
        match take try load_build_input(source, entry_name, pkg_options, library_dir, debug_assertions, true) {
            present(loaded_val) => {
                var loaded = take loaded_val
                var by_file = List<(usize, List<Doctest>, List<usize>)>()
                for (src_idx, list) in file_doctests.as_slice() {
                    var picks = List<usize>()
                    for idx in built.as_slice() {
                        if collected[idx].source_index == src_idx { picks.push(collected[idx].local_index) }
                    }
                    if picks.is_empty() { continue }
                    var copy_list = List<Doctest>()
                    for dt in list.as_slice() {
                        copy_list.push(Doctest(dt.mode, dt.phase.as_slice().to_vec(), dt.insertion, dt.line,
                            dt.name.as_slice().to_vec(), dt.code.as_slice().to_vec()))
                    }
                    by_file.push((src_idx, take copy_list, take picks))
                }
                if apply_doctest_overlays(mut loaded, by_file, debug_assertions).is_none() {
                    match take try prepare_test_harness(mut loaded, debug_assertions, true) {
                        present(found) => {
                            if let success(0) = capture build_llvm(loaded, combined_program.as_path(), checks, opt, BuildArtifact.Executable, clang) {
                                combined_ok = true
                                combined_entries = take found
                            }
                        },
                        none => {}
                    }
                }
            },
            none => {}
        }
        if combined_ok {
            for idx in built.as_slice() {
                let item = read collected[idx]
                let wanted = doctest_harness_name(base_loaded, item.source_index, item.local_index)
                for candidate in combined_entries.as_slice() {
                    if candidate.name.as_text() == wanted.as_text() {
                        targets[idx] = TestTarget(combined_program.to_path_buf(), candidate.index, true)
                        if let DoctestMode.NoRun = item.test.mode {
                            let _ = core.mem.replace(mut results[idx], present(TestResult(TestVerdict.Passed,
                                new(), List<u8>(), from_text("compiled, not run"), 0u128, true)))
                        }
                        break
                    }
                }
            }
        } else {
            for idx in built.as_slice() {
                let item = read collected[idx]
                let started = time.now()
                let single_name = format(f"doctest-{idx}")
                let single_program = temporary.join(single_name.as_text())
                var single_ok = false
                var single_entries = List<TestEntry>()
                match take try load_build_input(source, entry_name, pkg_options, library_dir, debug_assertions, true) {
                    present(loaded_val) => {
                        var loaded = take loaded_val
                        var by_file = List<(usize, List<Doctest>, List<usize>)>()
                        for (src_idx, list) in file_doctests.as_slice() {
                            if src_idx == item.source_index {
                                var copy_list = List<Doctest>()
                                for dt in list.as_slice() {
                                    copy_list.push(Doctest(dt.mode, dt.phase.as_slice().to_vec(), dt.insertion, dt.line,
                                        dt.name.as_slice().to_vec(), dt.code.as_slice().to_vec()))
                                }
                                by_file.push((src_idx, take copy_list, alloc.vec.from_array([item.local_index])))
                            }
                        }
                        if apply_doctest_overlays(mut loaded, by_file, debug_assertions).is_none() {
                            match take try prepare_test_harness(mut loaded, debug_assertions, true) {
                                present(found) => {
                                    if let success(0) = capture build_llvm(loaded, single_program.as_path(), checks, opt, BuildArtifact.Executable, clang) {
                                        single_ok = true
                                        single_entries = take found
                                    }
                                },
                                none => {}
                            }
                        }
                    },
                    none => {}
                }
                if single_ok {
                    let wanted = doctest_harness_name(base_loaded, item.source_index, item.local_index)
                    for candidate in single_entries.as_slice() {
                        if candidate.name.as_text() == wanted.as_text() {
                            targets[idx] = TestTarget(single_program.to_path_buf(), candidate.index, true)
                            if let DoctestMode.NoRun = item.test.mode {
                                let _ = core.mem.replace(mut results[idx], present(TestResult(TestVerdict.Passed,
                                    new(), List<u8>(), from_text("compiled, not run"), 0u128, true)))
                            }
                            break
                        }
                    }
                } else {
                    let _ = core.mem.replace(mut results[idx], present(TestResult(TestVerdict.Failed,
                        from_text("the example does not compile"), List<u8>(), new(), started.elapsed().as_nanos(), true)))
                }
            }
        }
        for idx in built.as_slice() {
            if results[idx].is_none() && !targets[idx].valid {
                let _ = core.mem.replace(mut results[idx], present(TestResult(TestVerdict.Infrastructure,
                    from_text("the harness has no test for this example"), List<u8>(), new(), 0u128, true)))
            }
        }
    }
    let run_outcome = capture run_selected_tests(doc_options, temporary.as_path(), entries, targets, selected, mut results)
    remove_work_directory(temporary.as_path())
    match take run_outcome {
        failure(error) => { throw take error },
        success(_) => {}
    }
    if try report_test_suite("doctest", entries, selected, results, filtered,
        requested.json, false, false) { 0 } else { 1 }
}

pub parent fn run_test(read args: env.ArgsOs): i32 throws io.Error {
    var input: usize? = none
    var cc: usize? = none
    var libraries: usize? = none
    var debug: bool? = none
    var target_selected = false
    var override_checks: bool? = none
    var package = PackageFlags(none, ResolveOptions(), false)
    var options = TestOptions(List<List<u8>>(), false, false, false, false, false, 1usize, none)
    var index = 2usize
    while index < args.len() {
        let option = args[index].as_os_str()
        if option.same(os_str_from_text("--exact")) {
            options.exact = true
        } else if option.same(os_str_from_text("--include-ignored")) {
            options.include_ignored = true
        } else if option.same(os_str_from_text("--ignored")) {
            options.only_ignored = true
        } else if option.same(os_str_from_text("--doc")) {
            options.doc_only = true
        } else if option.same(os_str_from_text("--format")) {
            index += 1usize
            if index == args.len() { return test_usage() }
            let value = args[index].as_os_str()
            if value.same(os_str_from_text("json")) { options.json = true }
            else if value.same(os_str_from_text("human")) { options.json = false }
            else { return test_usage() }
        } else if option.same(os_str_from_text("--jobs")) {
            index += 1usize
            if index == args.len() { return test_usage() }
            let present(jobs) = parse_positive_usize(args[index].as_os_str().as_bytes()) else { return test_usage() }
            options.jobs = jobs
        } else if option.same(os_str_from_text("--timeout")) {
            index += 1usize
            if index == args.len() { return test_usage() }
            let present(seconds) = parse_positive_usize(args[index].as_os_str().as_bytes()) else { return test_usage() }
            options.timeout_seconds = present(seconds)
        } else if option.same(os_str_from_text("--emit")) {
            index += 1usize
            if index == args.len() || !args[index].as_os_str().same(os_str_from_text("executable")) { return test_usage() }
        } else if option.same(os_str_from_text("--library-dir")) {
            index += 1usize
            if index == args.len() || libraries.is_present() { return test_usage() }
            let bytes = args[index].as_os_str().as_bytes()
            if !bytes.is_empty() && bytes[0usize] == b'-' { return test_usage() }
            libraries = present(index)
        } else if option.same(os_str_from_text("--cc")) {
            index += 1usize
            if index == args.len() || cc.is_present() { return test_usage() }
            let tool = args[index].as_os_str().as_bytes()
            if tool.is_empty() || tool[0usize] == b'-' { return test_usage() }
            cc = present(index)
        } else if option.same(os_str_from_text("--target")) {
            index += 1usize
            if index == args.len() || target_selected { return test_usage() }
            if !supported_target(args[index].as_os_str()) { return 1 }
            target_selected = true
        } else if option.same(os_str_from_text("--profile")) {
            index += 1usize
            if index == args.len() || debug.is_present() { return test_usage() }
            let profile = args[index].as_os_str()
            if profile.same(os_str_from_text("debug")) { debug = present(true) }
            else if profile.same(os_str_from_text("release")) { debug = present(false) }
            else { return test_usage() }
        } else if option.same(os_str_from_text("--overflow-checks")) {
            index += 1usize
            if index == args.len() || override_checks.is_present() { return test_usage() }
            let value = args[index].as_os_str()
            if value.same(os_str_from_text("on")) { override_checks = present(true) }
            else if value.same(os_str_from_text("off")) { override_checks = present(false) }
            else { return test_usage() }
        } else {
            match package.parse(args, mut index) {
                PackageOption.Invalid => { return test_usage() },
                PackageOption.Accepted => {},
                PackageOption.Other => {
                    let bytes = option.as_bytes()
                    if !bytes.is_empty() && bytes[0usize] == b'-' { return test_usage() }
                    if input.is_present() {
                        options.filters.push(bytes.to_vec())
                    } else {
                        if bytes.is_empty() { return test_usage() }
                        input = present(index)
                    }
                }
            }
        }
        index += 1usize
    }
    if options.include_ignored && options.only_ignored { return test_usage() }
    let source = if let present(selected) = input { path.path_from_os_str(args[selected].as_os_str()) }
        else { path.path_from_text(".") }
    if package.package_only && !package_input(source) {
        io.eprint("nylon: error[package]: --entry, --no-default-features, --registry, --locked, --offline and --frozen need a package directory or nylon.pkg [N0444]\n")
        return 2
    }
    let library_buf = if let present(idx) = libraries { path.path_from_os_str(args[idx].as_os_str()).to_path_buf() }
        else { super.default_library_dir() }
    let library_dir = library_buf.as_path()
    let debug_assertions = debug.or(true)
    let entry_name = if let present(selected) = package.entry { args[selected].as_os_str().to_str().or_panic() } else { "main" }
    package.options.include_dev = true
    let checked = if let present(value) = override_checks { value } else { debug_assertions }
    let checks = if checked { OverflowChecks.On } else { OverflowChecks.Off }
    let opt = if debug_assertions { OptLevel.Debug } else { OptLevel.Release }
    let clang = if let present(tool) = cc { path.path_from_os_str(args[tool].as_os_str()) }
        else { path.path_from_text("clang++") }
    var status = 0i32
    if !options.doc_only {
        let present(loaded_val) = take try load_build_input(source, entry_name, package.options, library_dir, debug_assertions, true) else { return 1 }
        var loaded = take loaded_val
        let present(entries) = take try prepare_test_harness(mut loaded, debug_assertions) else { return 1 }
        let present(temporary) = take create_command_directory() else { return 1 }
        let program = temporary.join("nylon-program")
        let unit_status = capture {
            let build_code = try build_llvm(loaded, program.as_path(), checks, opt, BuildArtifact.Executable, clang)
            if build_code != 0 {
                build_code
            } else {
                var selected = List<usize>()
                var filtered = 0usize
                var results = List<TestResult?>()
                var targets = List<TestTarget>()
                for idx in 0usize..entries.len() {
                    let entry = read entries[idx]
                    results.push(none)
                    targets.push(TestTarget(program.to_path_buf(), entry.index, true))
                    if matches_test(options, entry.name.as_bytes(), entry.ignored) {
                        selected.push(idx)
                    } else {
                        filtered += 1usize
                    }
                }
                try run_selected_tests(options, temporary.as_path(), entries, targets, selected, mut results)
                if try report_test_suite("test", entries, selected, results, filtered,
                    options.json, options.include_ignored, options.only_ignored) { 0 } else { 1 }
            }
        }
        remove_work_directory(temporary.as_path())
        match take unit_status {
            success(code) => { status = code },
            failure(error) => { throw error }
        }
    }
    if !options.only_ignored {
        let doc_status = try run_doctests(source, entry_name, package.options, library_dir,
            debug_assertions, checks, opt, clang, options, source)
        status = status | doc_status
    }
    status
}
