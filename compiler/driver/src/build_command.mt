import std.{ env, io, path, process }
import std.ffi.os_str_from_text
import std.io.Writer
import alloc.vec.List
import mettle_backend_llvm.{ OptLevel, OverflowChecks }
import mettle_foundation.{ SOURCE_BYTES, Span }
import mettle_packages.ResolveOptions
import mettle_pipeline.{ SourceFile, active_items, prepare_test_functions, refresh_inline_items, source_file }
import mettle_syntax.parse_expanded
import mettle_syntax.macros.Origin
import super.{ PackageFlags, PackageOption, invalid_arguments, load_build_input, package_input, report, report_module_error, supported_target }
import super.artifacts.{ BuildArtifact, build_llvm, create_work_directory, remove_work_directory }
import super.harness
import super.sources.PackageSources

pub parent copy enum BuildCommand { Build, Run, Bench }

fn build_usage(command: BuildCommand): i32 {
    if let BuildCommand.Run = command { return invalid_arguments() }
    if let BuildCommand.Bench = command {
        io.eprint("usage: mettle-selfhost bench INPUT [FILTER...] [--exact] [--include-ignored|--ignored] [--jobs N] [--format human|json] [build options]\n")
        return 2
    }
    io.eprint("usage: mettle-selfhost build INPUT -o OUTPUT [--standalone] [--target TRIPLE] [--library-dir PATH] [--emit executable|static|shared|object|llvm|ir|package] [--cc CXX] [--profile debug|release] [--overflow-checks on|off] [--entry NAME] [--features a,b] [--no-default-features] [--registry PATH] [--cache-dir PATH] [--locked|--offline|--frozen]\n")
    2
}

fn execute_artifact(read program: path.Path, read args: env.ArgsOs, first: usize): i32 throws io.Error {
    var command = process.command(program.as_os_str())
    for index in first..args.len() { command.arg(args[index].as_os_str()) }
    let status = match take capture command.status() {
        success(status) => status,
        failure(error) => {
            let reason = error.message()
            io.eprint(f"mettle: error[io]: cannot run the program: {reason}\n")
            return 1
        }
    }
    if let present(signal) = status.signal() {
        let description = harness.signal_description(signal)
        let text = description.as_text()
        io.eprint(f"mettle: program terminated by {text}\n")
        return 128 + signal
    }
    let present(code) = status.code() else {
        io.eprint("mettle: error[io]: cannot determine program exit status\n")
        return 1
    }
    code
}

pub parent fn create_command_directory(): path.PathBuf? {
    let root = env.temp_dir()
    match take capture create_work_directory(root.as_path(), os_str_from_text("")) {
        success(directory) => present(take directory),
        failure(error) => {
            let reason = error.message()
            io.eprint(f"mettle: error[io]: cannot create a temporary directory: {reason}\n")
            none
        }
    }
}

fn build_and_run(read loaded: PackageSources, checks: OverflowChecks, opt: OptLevel,
    read clang: path.Path, read args: env.ArgsOs, first: usize): i32 throws io.Error {
    let present(temporary) = take create_command_directory() else { return 1 }
    let program = temporary.join("mettle-program")
    let result = capture {
        let code = try build_llvm(loaded, program.as_path(), checks, opt, BuildArtifact.Executable, clang)
        if code == 0 { try execute_artifact(program.as_path(), args, first) } else { code }
    }
    remove_work_directory(temporary.as_path())
    match take result {
        success(code) => code,
        failure(error) => { throw error }
    }
}

fn prepare_benchmarks(mut loaded: PackageSources, debug_assertions: bool): List<harness.BenchEntry>? throws io.Error {
    let functions = match take capture prepare_test_functions(mut loaded.sources, 0usize) {
        success(entries) => take entries,
        failure(error) => {
            let _ = try report_module_error(loaded, error.span.source as usize, error, "")
            return none
        }
    }
    var generator = harness.harness(true)
    var entries = List<harness.BenchEntry>()
    for index in 0usize..functions.len() {
        let entry = read functions[index]
        if !entry.bench { continue }
        generator.add(index, entry.path, entry.fallible)
        entries.push(harness.BenchEntry(index, harness.benchmark_name(entry.path), entry.ignored,
            entry.ignore_reason.as_slice().to_vec()))
    }
    let generated = (take generator).source()
    let cutoff = source_file(loaded.sources, 0usize).bytes.len()
    if generated.as_bytes().len() > SOURCE_BYTES - cutoff {
        io.eprint("mettle: error[limit]: source file with generated harness must be smaller than 4 GiB\n")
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
        io.eprint("mettle: error[internal]: cannot parse the generated benchmark harness\n")
        let _ = report(syntax.diagnostics)
        return none
    }
    let items = match take capture active_items(bytes.as_slice(), syntax, loaded.root_features, debug_assertions) {
        success(items) => take items,
        failure(error) => {
            let _ = try report_module_error(loaded, 0usize, error, "")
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
        let _ = try report_module_error(loaded, 0usize, error, "")
        return none
    }
    if let failure(error) = take capture prepare_test_functions(mut loaded.sources, 0usize, present(cutoff as u32)) {
        let _ = try report_module_error(loaded, error.span.source as usize, error, "")
        return none
    }
    loaded.executable = true
    present(take entries)
}

fn build_and_bench(take sources: PackageSources, checks: OverflowChecks, opt: OptLevel,
    read clang: path.Path, debug_assertions: bool, read options: harness.BenchOptions): i32 throws io.Error {
    var loaded = take sources
    let present(entries) = take try prepare_benchmarks(mut loaded, debug_assertions) else { return 1 }
    let present(temporary) = take create_command_directory() else { return 1 }
    let program = temporary.join("mettle-program")
    let result = capture {
        let code = try build_llvm(loaded, program.as_path(), checks, opt, BuildArtifact.Executable, clang)
        if code == 0 { try harness.run_benchmarks(entries, options, program.as_path(), temporary.as_path()) }
        else { code }
    }
    remove_work_directory(temporary.as_path())
    match take result {
        success(code) => code,
        failure(error) => { throw error }
    }
}

pub parent fn run_build(read args: env.ArgsOs, command: BuildCommand): i32 throws io.Error {
    let execute = if let BuildCommand.Run = command { true } else { false }
    let bench = if let BuildCommand.Bench = command { true } else { false }
    let transient = execute || bench
    var input: usize? = none
    var output: usize? = none
    var emit: BuildArtifact? = none
    var cc: usize? = none
    var libraries: usize? = none
    var debug: bool? = none
    var target_selected = false
    var override_checks: bool? = none
    var package = PackageFlags(none, ResolveOptions(), false)
    var bench_options = harness.BenchOptions(List<List<u8>>(), false, false, false, false, 1usize)
    var index = 2usize
    var first = args.len()
    while index < args.len() {
        let option = args[index].as_os_str()
        if execute && option.same(os_str_from_text("--")) {
            first = index + 1usize
            break
        }
        if bench && option.same(os_str_from_text("--exact")) {
            bench_options.exact = true
        } else if bench && option.same(os_str_from_text("--include-ignored")) {
            bench_options.include_ignored = true
        } else if bench && option.same(os_str_from_text("--ignored")) {
            bench_options.only_ignored = true
        } else if bench && option.same(os_str_from_text("--format")) {
            index += 1usize
            if index == args.len() { return build_usage(command) }
            let value = args[index].as_os_str()
            if value.same(os_str_from_text("json")) { bench_options.json = true }
            else if value.same(os_str_from_text("human")) { bench_options.json = false }
            else { return build_usage(command) }
        } else if bench && option.same(os_str_from_text("--jobs")) {
            index += 1usize
            if index == args.len() { return build_usage(command) }
            let bytes = args[index].as_os_str().as_bytes()
            if bytes.is_empty() || bytes.len() > 4usize { return build_usage(command) }
            var jobs = 0usize
            for digit in bytes {
                if digit < b'0' || digit > b'9' { return build_usage(command) }
                jobs = jobs * 10usize + (digit - b'0') as usize
            }
            if jobs == 0usize { return build_usage(command) }
            bench_options.jobs = jobs
        } else if option.same(os_str_from_text("-o")) {
            index += 1usize
            if index == args.len() || output.is_present() || transient { return build_usage(command) }
            output = present(index)
        } else if option.same(os_str_from_text("--emit")) {
            index += 1usize
            if index == args.len() || emit.is_present() { return build_usage(command) }
            let value = args[index].as_os_str()
            if transient && !value.same(os_str_from_text("executable")) { return build_usage(command) }
            if value.same(os_str_from_text("llvm")) { emit = present(BuildArtifact.Llvm) }
            else if value.same(os_str_from_text("object")) { emit = present(BuildArtifact.Object) }
            else if value.same(os_str_from_text("executable")) { emit = present(BuildArtifact.Executable) }
            else if value.same(os_str_from_text("static")) || value.same(os_str_from_text("staticlib")) {
                emit = present(BuildArtifact.StaticLibrary)
            } else if value.same(os_str_from_text("shared")) || value.same(os_str_from_text("dylib")) ||
                value.same(os_str_from_text("cdylib")) {
                emit = present(BuildArtifact.SharedLibrary)
            } else if value.same(os_str_from_text("ir")) || value.same(os_str_from_text("native-ir")) {
                emit = present(BuildArtifact.NativeIr)
            } else if value.same(os_str_from_text("package")) {
                emit = present(BuildArtifact.Package)
            } else {
                return build_usage(command)
            }
        } else if option.same(os_str_from_text("--library-dir")) {
            index += 1usize
            if index == args.len() || libraries.is_present() { return build_usage(command) }
            let bytes = args[index].as_os_str().as_bytes()
            if !bytes.is_empty() && bytes[0usize] == b'-' { return build_usage(command) }
            libraries = present(index)
        } else if option.same(os_str_from_text("--cc")) {
            index += 1usize
            if index == args.len() || cc.is_present() { return build_usage(command) }
            let tool = args[index].as_os_str().as_bytes()
            if tool.is_empty() || tool[0usize] == b'-' { return build_usage(command) }
            cc = present(index)
        } else if option.same(os_str_from_text("--target")) {
            index += 1usize
            if index == args.len() || target_selected { return build_usage(command) }
            if !supported_target(args[index].as_os_str()) { return 1 }
            target_selected = true
        } else if option.same(os_str_from_text("--profile")) {
            index += 1usize
            if index == args.len() || debug.is_present() { return build_usage(command) }
            let profile = args[index].as_os_str()
            if profile.same(os_str_from_text("debug")) { debug = present(true) }
            else if profile.same(os_str_from_text("release")) { debug = present(false) }
            else { return build_usage(command) }
        } else if option.same(os_str_from_text("--overflow-checks")) {
            index += 1usize
            if index == args.len() || override_checks.is_present() { return build_usage(command) }
            let value = args[index].as_os_str()
            if value.same(os_str_from_text("on")) { override_checks = present(true) }
            else if value.same(os_str_from_text("off")) { override_checks = present(false) }
            else { return build_usage(command) }
        } else {
            if execute && option.same(os_str_from_text("--standalone")) { return build_usage(command) }
            match package.parse(args, mut index) {
                PackageOption.Invalid => { return build_usage(command) },
                PackageOption.Accepted => {},
                PackageOption.Other => {
                    let bytes = option.as_bytes()
                    if !bytes.is_empty() && bytes[0usize] == b'-' { return build_usage(command) }
                    if input.is_present() {
                        if !bench { return build_usage(command) }
                        bench_options.filters.push(bytes.to_vec())
                    } else {
                        if bytes.is_empty() { return build_usage(command) }
                        input = present(index)
                    }
                }
            }
        }
        index += 1usize
    }
    let present(input_index) = input else { return build_usage(command) }
    if !transient && output.is_none() { return build_usage(command) }
    if bench_options.include_ignored && bench_options.only_ignored { return build_usage(command) }
    let source = path.path_from_os_str(args[input_index].as_os_str())
    if package.package_only && !package_input(source) {
        io.eprint("mettle: error[package]: --entry, --no-default-features, --registry, --locked, --offline and --frozen need a package directory or package.mettle\n")
        return 2
    }
    let library_dir = if let present(index) = libraries { path.path_from_os_str(args[index].as_os_str()) }
        else if bench { path.path_from_text("library") }
        else { path.path_from_text("") }
    let debug_assertions = debug.or(!bench)
    let entry = if let present(selected) = package.entry { args[selected].as_os_str().to_str().or_panic() } else { "main" }
    package.options.include_dev = bench
    let present(loaded_input) = take try load_build_input(source, entry, package.options, library_dir, debug_assertions, bench) else { return 1 }
    let artifact = emit.or(BuildArtifact.Executable)
    var loaded = take loaded_input
    if !package_input(source) {
        match artifact {
            BuildArtifact.StaticLibrary | BuildArtifact.SharedLibrary | BuildArtifact.Package => {
                loaded.executable = false
            },
            _ => {}
        }
    }
    let checked = if let present(value) = override_checks { value } else { debug_assertions }
    let checks = if checked { OverflowChecks.On } else { OverflowChecks.Off }
    let opt = if debug_assertions { OptLevel.Debug } else { OptLevel.Release }
    let clang = if let present(tool) = cc { path.path_from_os_str(args[tool].as_os_str()) }
        else { path.path_from_text("clang++") }
    if execute { return try build_and_run(loaded, checks, opt, clang, args, first) }
    if bench { return try build_and_bench(take loaded, checks, opt, clang, debug_assertions, bench_options) }
    let output_index = output.or_panic()
    try build_llvm(loaded, path.path_from_os_str(args[output_index].as_os_str()), checks, opt,
        artifact, clang)
}
