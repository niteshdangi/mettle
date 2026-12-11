import alloc.string.{ String, new }
import alloc.vec.List
import core.convert.From
import core.text.Text
import std.{ fs, io, path, process, sys, time }
import std.ffi.os_str_from_text
import std.io.Writer
import std.macros.format
import super.inspection.write_json_text

extern "C" {
    unsafe fn strsignal(signal: i32): ptr<read u8>;
}

pub parent const TEST_SELECTOR: read Text from static = "--mettle-test-run"
pub parent const BENCH_SELECTOR: read Text from static = "--mettle-bench-run"
pub parent const USAGE_STATUS: i32 = 64
pub parent const FAILURE_STATUS: i32 = 70
pub parent const BENCH_SAMPLES: usize = 11

pub parent type Harness { functions: String; cases: String; bench: bool }

pub parent fn harness(bench: bool): Harness {
    Harness(new(), new(), bench)
}

extend Harness {
    pub parent mut fn add(index: usize, read path: List<List<u8>>, fallible: bool): Unit {
        var call = new()
        for component in path.as_slice() {
            if !call.is_empty() { call.push_str(".") }
            call.push_str("`")
            call.push_str(core.text.from_utf8(component.as_slice()).or_panic())
            call.push_str("`")
        }
        call.push_str("()")
        let target = call.as_text()
        if self.bench {
            self.functions.push_str(format(f"\nfn mettle_harness_sample_{index}(iterations: u64): u64 {{\n    let start = std.time.now()\n    var count = 0u64\n    while count < iterations {{\n").as_text())
            let capture_prefix = if fallible { "capture " } else { "" }
            self.functions.push_str(format(f"        let _ = core.hint.black_box({capture_prefix}{target})\n").as_text())
            self.functions.push_str("        count += 1u64\n    }\n    start.elapsed().as_nanos() as u64\n}\n")
            self.functions.push_str(format(f"fn mettle_harness_run_{index}(): i32 {{\n    var iterations = 1u64\n    var total = mettle_harness_sample_{index}(iterations)\n    while total < 10000000u64 && iterations < 1000000000000u64 {{\n        iterations *= 2u64\n        total = mettle_harness_sample_{index}(iterations)\n    }}\n").as_text())
            self.functions.push_str("    std.io.print(f\"{iterations}\")\n    var sample = 0usize\n")
            self.functions.push_str(format(f"    while sample < {BENCH_SAMPLES}usize {{\n        let nanoseconds = mettle_harness_sample_{index}(iterations)\n").as_text())
            self.functions.push_str("        std.io.print(f\" {nanoseconds}\")\n        sample += 1usize\n    }\n    std.io.print(\"\\n\")\n    0\n}\n")
        } else {
            self.functions.push_str(format(f"\nfn mettle_harness_run_{index}(): i32 {{\n").as_text())
            if fallible {
                self.functions.push_str(format(f"    let outcome = capture {target}\n    if outcome.is_success() {{ 0 }} else {{ {FAILURE_STATUS} }}\n").as_text())
            } else {
                self.functions.push_str(format(f"    {target}\n    0\n").as_text())
            }
            self.functions.push_str("}\n")
        }
        self.cases.push_str(format(f"    if args[2usize].as_os_str().same(std.ffi.os_str_from_text(\"{index}\")) {{ return mettle_harness_run_{index}() }}\n").as_text())
    }

    pub parent take fn source(): String {
        let selector = if self.bench { BENCH_SELECTOR } else { TEST_SELECTOR }
        var generated = take self.functions
        generated.push_str(format(f"\nfn main(): i32 {{\n    let args = std.env.args_os()\n    if args.len() != 3usize {{ return {USAGE_STATUS} }}\n    if !args[1usize].as_os_str().same(std.ffi.os_str_from_text(\"{selector}\")) {{ return {USAGE_STATUS} }}\n").as_text())
        generated.push_str(self.cases.as_text())
        generated.push_str(format(f"    {USAGE_STATUS}\n}}\n").as_text())
        generated
    }
}

pub parent type BenchOptions {
    pub parent filters: List<List<u8>>
    pub parent exact: bool
    pub parent include_ignored: bool
    pub parent only_ignored: bool
    pub parent json: bool
    pub parent jobs: usize
}

pub parent type BenchEntry {
    pub parent index: usize
    pub parent name: String
    pub parent ignored: bool
    pub parent reason: List<u8>
}

pub parent fn benchmark_name(read path: List<List<u8>>): String {
    var name = new()
    for component in path.as_slice() {
        if !name.is_empty() { name.push_str(".") }
        name.push_str(core.text.from_utf8(component.as_slice()).or_panic())
    }
    name
}

pub parent fn signal_description(signal: i32): String {
    let pointer = unsafe { strsignal(signal) }
    if pointer == core.ptr.null<u8>() { return format(f"signal {signal}") }
    let bytes = unsafe { sys.bytes_from_c(pointer) }
    let name = String.from_utf8_lossy(bytes.as_slice())
    let description = name.as_text()
    format(f"signal {signal} ({description})")
}

extend BenchOptions {
    fn matches(read entry: BenchEntry): bool {
        if self.only_ignored && !entry.ignored { return false }
        if self.filters.is_empty() { return true }
        let name = entry.name.as_bytes()
        for filter in self.filters.as_slice() {
            let bytes = filter.as_slice()
            if self.exact {
                if name == bytes { return true }
            } else {
                if bytes.is_empty() { return true }
                for part in name.windows(bytes.len()) {
                    if part == bytes { return true }
                }
            }
        }
        false
    }
}

type Measurement {
    iterations: u64
    samples: List<u64>
}

fn ascii_space(byte: u8): bool {
    byte == b' ' || byte == b'\t' || byte == b'\n' || byte == 12u8 || byte == b'\r'
}

fn measurement(read bytes: [u8]): Measurement? {
    let success(text) = core.text.from_utf8(bytes) else { return none }
    // Words are cut by index: the native compiler does not yet lower `split_ascii_whitespace`.
    var numbers = List<u64>()
    var cursor = 0usize
    while cursor < bytes.len() {
        if ascii_space(bytes[cursor]) { cursor += 1usize; continue }
        var end = cursor
        while end < bytes.len() && !ascii_space(bytes[end]) { end += 1usize }
        let word = text.split_at(end).0.split_at(cursor).1
        cursor = end
        let success(value) = capture core.num.parse<u64>(word) else {
            if numbers.is_empty() { return none }
            break
        }
        numbers.push(value)
    }
    if numbers.is_empty() { return none }
    let iterations = numbers[0usize]
    if iterations == 0u64 { return none }
    var samples = List<u64>()
    for index in 1usize..numbers.len() {
        if samples.len() == BENCH_SAMPLES { return none }
        let sample = numbers[index]
        samples.push(sample)
    }
    if samples.len() != BENCH_SAMPLES { return none }
    samples.sort()
    present(Measurement(iterations, take samples))
}

fn rate(nanos: u64, iterations: u64): String {
    let divisor = iterations as u128
    let decimal = nanos / iterations < 100u64
    let scaled = nanos as u128 * if decimal { 100u128 } else { 1u128 }
    let whole = scaled / divisor
    let remainder = scaled % divisor
    let rounded = whole + if remainder * 2u128 > divisor ||
        (remainder * 2u128 == divisor && whole % 2u128 != 0u128) { 1u128 } else { 0u128 }
    if !decimal { return format(f"{rounded}") }
    let integer = rounded / 100u128
    let tens = (rounded / 10u128) % 10u128
    let ones = rounded % 10u128
    format(f"{integer}.{tens}{ones}")
}

fn json_benchmark(mut out: Writer, read name: Text, read verdict: Text, duration: u128,
    read output: [u8], read message: [u8]): Unit throws io.Error {
    try out.write("{\"event\":\"test\",\"name\":\"")
    try write_json_text(mut out, name.as_bytes(), false)
    try out.write(f"\",\"outcome\":\"{verdict}\",\"duration_ns\":{duration},\"output\":\"")
    try write_json_text(mut out, output, false)
    try out.write("\",\"message\":\"")
    try write_json_text(mut out, message, false)
    try out.write("\"}\n")
}

fn ignore_benchmark(mut out: Writer, read entry: BenchEntry, json: bool): Unit throws io.Error {
    let name = entry.name.as_text()
    if json {
        try json_benchmark(mut out, name, "ignored", 0u128, b"", entry.reason.as_slice())
        return
    }
    try out.write(f"bench {name} ... ignored")
    if !entry.reason.is_empty() {
        try out.write(", ")
        try out.write_all(entry.reason.as_slice())
    }
    try out.write("\n")
}

type BenchOutcome {
    passed: bool
    duration: u128
    bytes: List<u8>
    reason: String
    iterations: u64
    min_ns: u64
    median_ns: u64
    max_ns: u64
}

type PendingBench {
    selection_pos: usize
    file: path.PathBuf
    started: time.Instant
    child: process.Child
}

enum BenchExit { Running, Exited(process.ExitStatus), StartError(io.Error) }

fn spawn_benchmark(read file: path.Path, read program: path.Path, index: usize): process.Child throws io.Error {
    let stream = try fs.create(file)
    let errors = try stream.try_clone()
    var command = process.command(program.as_os_str())
    let argument = format(f"{index}")
    command.arg(os_str_from_text(BENCH_SELECTOR))
    command.arg(os_str_from_text(argument.as_text()))
    command.stdin(process.Stdio.Null)
    command.stdout(process.Stdio.Descriptor(sys.OwnedFd.(From<fs.File>).from(take stream)))
    command.stderr(process.Stdio.Descriptor(sys.OwnedFd.(From<fs.File>).from(take errors)))
    try command.spawn()
}

fn summarize_benchmark(read exit_result: BenchExit, take bytes: List<u8>, duration: u128): BenchOutcome {
    let result = measurement(bytes.as_slice())
    let reason = match read exit_result {
        BenchExit.Running => alloc.string.from_text("benchmark still running"),
        BenchExit.StartError(error) => {
            let message = error.message()
            format(f"cannot start: {message}")
        },
        BenchExit.Exited(exit) => {
            if let present(signal) = exit.signal() {
                let description = signal_description(signal)
                let text = description.as_text()
                format(f"terminated by {text}")
            } else if let present(code) = exit.code(), code != 0 {
                format(f"exit status {code}")
            } else if result.is_none() {
                alloc.string.from_text("invalid benchmark output")
            } else { new() }
        }
    }
    let passed = reason.is_empty()
    let (iterations, min_ns, median_ns, max_ns) = if passed, let present(stats) = take result {
        (stats.iterations, stats.samples[0usize], stats.samples[BENCH_SAMPLES / 2usize], stats.samples[BENCH_SAMPLES - 1usize])
    } else { (0u64, 0u64, 0u64, 0u64) }
    BenchOutcome(passed, duration, take bytes, take reason, iterations, min_ns, median_ns, max_ns)
}

fn report_benchmark(mut out: Writer, read entry: BenchEntry, read outcome: BenchOutcome, json: bool): bool throws io.Error {
    let name = entry.name.as_text()
    if json {
        let verdict = if outcome.passed { "measured" } else { "failed" }
        try json_benchmark(mut out, name, verdict, outcome.duration, outcome.bytes.as_slice(), outcome.reason.as_bytes())
    } else if !outcome.passed {
        let message = outcome.reason.as_text()
        try out.write(f"bench {name} ... FAILED ({message})\n")
        try out.write_all(outcome.bytes.as_slice())
    } else {
        let iterations = outcome.iterations
        let median = rate(outcome.median_ns, iterations)
        let minimum = rate(outcome.min_ns, iterations)
        let maximum = rate(outcome.max_ns, iterations)
        let middle = median.as_text()
        let low = minimum.as_text()
        let high = maximum.as_text()
        try out.write_line(f"bench {name} ... {middle} ns/iter (median of {BENCH_SAMPLES} samples; min {low}, max {high}; {iterations} iterations per sample)")
    }
    outcome.passed
}

fn measure_benchmark(mut out: Writer, read entry: BenchEntry, read program: path.Path,
    read directory: path.Path, json: bool): bool throws io.Error {
    let index = entry.index
    let filename = format(f"bench-{index}.txt")
    let file = directory.join(filename.as_text())
    let started = time.now()
    let exit_result = match take capture {
        var child = try spawn_benchmark(file.as_path(), program, index)
        try child.wait()
    } {
        success(exit) => BenchExit.Exited(exit),
        failure(error) => BenchExit.StartError(take error)
    }
    let bytes = match take capture fs.read_bytes(file) {
        success(data) => take data,
        failure(_) => List<u8>()
    }
    let duration = started.elapsed().as_nanos()
    let outcome = summarize_benchmark(exit_result, take bytes, duration)
    try report_benchmark(mut out, entry, outcome, json)
}

pub parent fn run_benchmarks(read entries: List<BenchEntry>, read options: BenchOptions,
    read program: path.Path, read directory: path.Path): i32 throws io.Error {
    var out = io.buf_writer(io.stdout())
    var selected = List<usize>()
    var ignored = 0usize
    for index in 0usize..entries.len() {
        let entry = read entries[index]
        if options.matches(entry) {
            selected.push(index)
            if entry.ignored && !options.include_ignored && !options.only_ignored { ignored += 1usize }
        }
    }
    let total = selected.len()
    let filtered = entries.len() - total
    if options.json {
        try out.write(f"{{\"event\":\"suite\",\"name\":\"bench\",\"total\":{total},\"filtered\":{filtered}}}\n")
    } else {
        let suffix = if total == 1usize { "benchmark" } else { "benchmarks" }
        try out.write_line(f"running {total} {suffix}")
        for index in selected.as_slice() {
            let entry = read entries[index]
            if entry.ignored && !options.include_ignored && !options.only_ignored {
                try ignore_benchmark(mut out, entry, false)
            }
        }
    }
    try out.flush()
    var measured = 0usize
    var failed = 0usize
    if options.jobs <= 1usize {
        for index in selected.as_slice() {
            let entry = read entries[index]
            if entry.ignored && !options.include_ignored && !options.only_ignored {
                if options.json { try ignore_benchmark(mut out, entry, true) }
            } else if try measure_benchmark(mut out, entry, program, directory, options.json) {
                measured += 1usize
            } else { failed += 1usize }
            try out.flush()
        }
    } else {
        var results = List<BenchOutcome?>()
        for _ in 0usize..selected.len() { results.push(none) }
        var active = List<PendingBench>()
        var next_pos = 0usize
        while next_pos < selected.len() || !active.is_empty() {
            while active.len() < options.jobs && next_pos < selected.len() {
                let pos = next_pos
                next_pos += 1usize
                let entry = read entries[selected[pos]]
                if entry.ignored && !options.include_ignored && !options.only_ignored { continue }
                let index = entry.index
                let filename = format(f"bench-{index}.txt")
                let file = directory.join(filename.as_text())
                let started = time.now()
                match take capture spawn_benchmark(file.as_path(), program, index) {
                    success(child) => active.push(PendingBench(pos, take file, started, take child)),
                    failure(error) => {
                        let outcome = summarize_benchmark(BenchExit.StartError(take error), List<u8>(), started.elapsed().as_nanos())
                        let _ = core.mem.replace(mut results[pos], present(take outcome))
                    }
                }
            }
            var progressed = false
            var i = 0usize
            while i < active.len() {
                let status = match take capture active[i].child.try_wait() {
                    success(present(exit)) => BenchExit.Exited(exit),
                    success(none) => BenchExit.Running,
                    failure(error) => BenchExit.StartError(take error)
                }
                if let BenchExit.Running = status {
                    i += 1usize
                } else {
                    let item = active.remove(i)
                    let duration = item.started.elapsed().as_nanos()
                    let bytes = match take capture fs.read_bytes(item.file.as_path()) {
                        success(data) => take data,
                        failure(_) => List<u8>()
                    }
                    let outcome = summarize_benchmark(status, take bytes, duration)
                    let _ = core.mem.replace(mut results[item.selection_pos], present(take outcome))
                    progressed = true
                }
            }
            if !progressed && !active.is_empty() {
                time.sleep(time.from_millis(5u64))
            }
        }
        for pos in 0usize..selected.len() {
            let entry = read entries[selected[pos]]
            if entry.ignored && !options.include_ignored && !options.only_ignored {
                if options.json { try ignore_benchmark(mut out, entry, true) }
            } else {
                let present(outcome) = core.mem.replace(mut results[pos], none) else { continue }
                if try report_benchmark(mut out, entry, outcome, options.json) {
                    measured += 1usize
                } else { failed += 1usize }
            }
            try out.flush()
        }
    }
    if options.json {
        try out.write(f"{{\"event\":\"summary\",\"measured\":{measured},\"failed\":{failed},\"ignored\":{ignored},\"filtered\":{filtered}}}\n")
    } else {
        let outcome = if failed == 0usize { "ok" } else { "FAILED" }
        try out.write_line(f"\nbench result: {outcome}. {measured} measured; {failed} failed; {ignored} ignored; {filtered} filtered out")
    }
    try out.flush()
    if failed == 0usize { 0 } else { 1 }
}
