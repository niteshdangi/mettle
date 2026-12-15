import std.{ env, fs, io, path, process }
import std.ffi.os_str_from_text
import std.io.Writer
import std.macros.format
import alloc.string.{ String, from_text }
import alloc.vec.List
import core.text.Text
import mettle_backend_llvm.{ OptLevel, OverflowChecks }
import mettle_foundation.{ SOURCE_BYTES, Span }
import mettle_packages.{ BlobError, CacheKey, ResolveOptions, StoreLimits, acquire_build_lease, cache_root, commit_project, materialize_entry, write_artifact }
import mettle_pipeline.{ SourceFile, active_items, prepare_test_functions, refresh_inline_items, source_file }
import mettle_syntax.{ Kind, parse_expanded, reference_kind, tokenize }
import mettle_syntax.macros.Origin
import super.{ METTLE_VERSION, PackageFlags, PackageOption, file_identity, invalid_arguments, load_build_input_emits, package_input, report, report_module_error, supported_target }
import super.artifacts.{ BuildArtifact, build_llvm, create_work_directory, remove_work_directory, runtime_archive }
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
            let _ = try report_module_error(loaded, error.span.source as usize, error)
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
            let _ = try report_module_error(loaded, 0usize, error)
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
        let _ = try report_module_error(loaded, 0usize, error)
        return none
    }
    if let failure(error) = take capture prepare_test_functions(mut loaded.sources, 0usize, present(cutoff as u32)) {
        let _ = try report_module_error(loaded, error.span.source as usize, error)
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

// Build cache settings from `--no-cache`, `--explain`, `--cache-limit-kib`,
// `--cache-max-age-days` and METTLE_CACHE_LIMIT_KIB.
type CacheSettings {
    explain: bool
    disabled: bool
    limit_kib: u64
    max_age_days: u64
}

fn cache_number(read bytes: [u8]): u64? {
    if bytes.is_empty() || bytes.len() >= 10usize { return none }
    var value = 0u64
    for digit in bytes {
        if digit < b'0' || digit > b'9' { return none }
        value = value * 10u64 + (digit - b'0') as u64
    }
    present(value)
}

fn artifact_suffix(read format: Text): read Text from static {
    let bytes = format.as_bytes()
    if bytes == b"static" || bytes == b"staticlib" { ".a" }
    else if bytes == b"shared" || bytes == b"dylib" || bytes == b"cdylib" { ".so" }
    else if bytes == b"object" { ".o" }
    else if bytes == b"llvm" { ".ll" }
    else if bytes == b"ir" || bytes == b"native-ir" { ".ir" }
    else { "" }
}

// Whether a build output names (or links to) a file the build reads.
fn output_overwrites_source(read loaded: PackageSources, read outputs: List<path.PathBuf>): bool {
    let at_fdcwd = -100i32
    for output in outputs.as_slice() {
        let written = match take capture file_identity(at_fdcwd, output.as_os_str().as_bytes(), 0i32) {
            success(identity) => identity,
            failure(_) => { continue }
        }
        for item in loaded.paths.as_slice() {
            let source = item.source.as_os_str().as_bytes()
            if source.is_empty() { continue }
            if let success(identity) = capture file_identity(at_fdcwd, source, 0i32) {
                if identity == written { return true }
            }
        }
    }
    false
}

fn add_stamp(mut key: CacheKey, read tag: Text, read file: path.Path): Unit {
    key.add(tag.as_bytes())
    match take capture fs.metadata(file) {
        success(info) => {
            let size = info.len()
            let modified = info.modified()
            let seconds = modified.unix_secs()
            var nanos = 0u32
            if let success(elapsed) = capture modified.duration_since(std.time.unix_epoch()) { nanos = elapsed.subsec_nanos() }
            let stamp = format(f"{size} {seconds} {nanos}")
            key.add(stamp.as_text().as_bytes())
        },
        failure(_) => { key.add("missing".as_bytes()) }
    }
}

// Lexical content with parser-significant line breaks: comments and layout do
// not change it, a line break between two tokens does. A source that does not
// lex cleanly counts whole.
fn add_source_tokens(mut key: CacheKey, read bytes: [u8]): Unit {
    let lexed = tokenize(bytes, 0u32)
    if lexed.diagnostics.error_count != 0usize {
        key.add("text:".as_bytes())
        key.add(bytes)
        return
    }
    key.add("tokens:".as_bytes())
    var started = false
    var newline = false
    for token in lexed.tokens.as_slice() {
        if token.kind.is(Kind.Space) { continue }
        if token.kind.is(Kind.End) { break }
        let text = read bytes[token.span.begin as usize..token.span.end as usize]
        if token.kind.is(Kind.Comment) {
            for byte in text {
                if byte == b'\n' || byte == b'\r' { newline = started }
            }
            continue
        }
        if token.kind.is(Kind.Newline) {
            newline = started
            continue
        }
        if newline { key.add("\n".as_bytes()) }
        started = true
        newline = false
        key.add([reference_kind(token.kind) as u8])
        key.add(text)
    }
}

fn build_cache_key(read loaded: PackageSources, read output: path.Path, artifact: BuildArtifact,
    debug_assertions: bool, checked: bool, read clang: path.Path, read entry: Text,
    read features: List<String>): String {
    var key = CacheKey("mettle-native-build-key-1")
    key.add(METTLE_VERSION.as_bytes())
    match take capture env.current_exe() {
        success(executable) => { add_stamp(mut key, "compiler", executable.as_path()) },
        failure(_) => { key.add("compiler unknown".as_bytes()) }
    }
    match take capture runtime_archive() {
        success(runtime) => { add_stamp(mut key, "runtime", runtime.as_path()) },
        failure(_) => { key.add("runtime unknown".as_bytes()) }
    }
    let emit = if let BuildArtifact.Object = artifact { "object" } else { "executable" }
    key.add(emit.as_bytes())
    let kind = if loaded.executable { "executable" } else { "library" }
    key.add(kind.as_bytes())
    let profile = if debug_assertions { "debug" } else { "release" }
    key.add(profile.as_bytes())
    let overflow = if checked { "checks" } else { "wrap" }
    key.add(overflow.as_bytes())
    key.add(clang.as_os_str().as_bytes())
    key.add(entry.as_bytes())
    if let present(name) = output.file_name() {
        key.add("name".as_bytes())
        key.add(name.as_bytes())
    }
    for feature in features.as_slice() {
        key.add("feature".as_bytes())
        key.add(feature.as_text().as_bytes())
    }
    for feature in loaded.root_features.as_slice() {
        key.add("root-feature".as_bytes())
        key.add(feature.as_text().as_bytes())
    }
    for selected in loaded.package_features.as_slice() {
        key.add("package-features".as_bytes())
        for feature in selected.as_slice() { key.add(feature.as_text().as_bytes()) }
    }
    for index in 0usize..loaded.paths.len() {
        let source = loaded.paths[index].source.as_os_str().as_bytes()
        if source.is_empty() { continue }
        key.add("source".as_bytes())
        key.add(source)
        add_source_tokens(mut key, source_file(loaded.sources, index).bytes.as_slice())
    }
    (take key).finish()
}

// One project per root source and output-affecting configuration: a newer
// build of it releases the entries of the build it replaces.
fn build_project_identity(read root: path.Path, artifact: BuildArtifact, executable: bool,
    debug_assertions: bool, checked: bool, read features: List<String>): String {
    var key = CacheKey("mettle-native-project-1")
    key.add(root.as_os_str().as_bytes())
    let profile = if debug_assertions { "debug" } else { "release" }
    key.add(profile.as_bytes())
    let emit = if let BuildArtifact.Object = artifact { "object" } else { "executable" }
    key.add(emit.as_bytes())
    let kind = if executable { "executable" } else { "library" }
    key.add(kind.as_bytes())
    let overflow = if checked { "checks" } else { "wrap" }
    key.add(overflow.as_bytes())
    for feature in features.as_slice() { key.add(feature.as_text().as_bytes()) }
    (take key).finish()
}

fn cached_build(read loaded: PackageSources, read output: path.Path, checks: OverflowChecks, opt: OptLevel,
    artifact: BuildArtifact, read clang: path.Path, read settings: CacheSettings, read directory: path.PathBuf?,
    read key: String, read project: String): i32 throws io.Error {
    let present(root) = take cache_root(directory) else {
        return try build_llvm(loaded, output, checks, opt, artifact, clang)
    }
    let short = key.as_text().split_at(12usize).0
    let lease = match take capture acquire_build_lease(root.as_path(), key.as_text()) {
        success(held) => present(take held),
        failure(_) => none
    }
    if lease.is_none() {
        if settings.explain { io.eprint("mettle: cache unavailable: could not acquire build lease\n") }
        return try build_llvm(loaded, output, checks, opt, artifact, clang)
    }
    match take capture materialize_entry(root.as_path(), key.as_text(), output) {
        success(true) => {
            if settings.explain { io.eprint(f"mettle: cache hit {short}: compile and link skipped\n") }
            return 0
        },
        success(false) => {
            if settings.explain { io.eprint(f"mettle: cache miss {short}\n") }
        },
        failure(BlobError.Corrupt) => {
            if settings.explain { io.eprint(f"mettle: cache entry corrupt, rebuilding {short}\n") }
        },
        failure(_) => {
            if settings.explain { io.eprint(f"mettle: cache miss {short}\n") }
        }
    }
    let status = try build_llvm(loaded, output, checks, opt, artifact, clang)
    if status != 0 { return status }
    let executable = if let BuildArtifact.Executable = artifact { true } else { false }
    let stored = match take capture write_artifact(root.as_path(), key.as_text(), output, executable) {
        success(_) => true,
        failure(_) => false
    }
    if settings.explain {
        if stored { io.eprint(f"mettle: cache stored {short}\n") }
        else { io.eprint(f"mettle: cache could not store {short}\n") }
    }
    let source = if loaded.paths.is_empty() { path.path_from_text("").to_path_buf() }
        else { loaded.paths[0usize].source.to_path_buf() }
    let limits = StoreLimits(settings.limit_kib * 1024u64, settings.max_age_days)
    var keys = List<String>()
    keys.push(from_text(key.as_text()))
    match take capture commit_project(root.as_path(), project.as_text(), source.as_path(), keys.as_slice(), limits, key.as_text()) {
        success(notes) => {
            if settings.explain {
                for note in notes.as_slice() {
                    let text = note.as_text()
                    io.eprint(f"mettle: cache {text}\n")
                }
            }
        },
        failure(_) => {}
    }
    0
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
    var settings = CacheSettings(false, false, 0u64, 30u64)
    if let present(configured) = take env.var_os(os_str_from_text("METTLE_CACHE_LIMIT_KIB")) {
        if let present(value) = cache_number(configured.as_bytes()) { settings.limit_kib = value }
    }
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
        } else if option.same(os_str_from_text("--explain")) {
            settings.explain = true
        } else if option.same(os_str_from_text("--no-cache")) {
            settings.disabled = true
        } else if option.same(os_str_from_text("--cache-limit-kib")) || option.same(os_str_from_text("--cache-max-age-days")) {
            let limit = option.same(os_str_from_text("--cache-limit-kib"))
            index += 1usize
            if index == args.len() { return build_usage(command) }
            let present(value) = cache_number(args[index].as_os_str().as_bytes()) else { return build_usage(command) }
            if limit { settings.limit_kib = value } else { settings.max_age_days = value }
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
    let library_buf = if let present(index) = libraries { path.path_from_os_str(args[index].as_os_str()).to_path_buf() }
        else { super.default_library_dir() }
    let library_dir = library_buf.as_path()
    let debug_assertions = debug.or(!bench)
    let entry = if let present(selected) = package.entry { args[selected].as_os_str().to_str().or_panic() } else { "main" }
    package.options.include_dev = bench
    var emits = List<String>()
    let present(loaded_input) = take try load_build_input_emits(source, entry, package.options, library_dir, debug_assertions, mut emits, bench) else { return 1 }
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
    let output_path = path.path_from_os_str(args[output_index].as_os_str())
    var outputs = List<path.PathBuf>()
    if emits.len() > 1usize {
        for format in emits.as_slice() {
            var named = output_path.as_os_str().as_bytes().to_vec()
            named.extend_from_slice(artifact_suffix(format.as_text()).as_bytes())
            outputs.push(path.path_buf_from_bytes(named.as_slice()))
        }
    } else {
        outputs.push(output_path.to_path_buf())
    }
    if output_overwrites_source(loaded, outputs) {
        io.eprint("mettle: error[io]: output would overwrite the source\n")
        return 1
    }
    let cacheable = match artifact { BuildArtifact.Executable | BuildArtifact.Object => true, _ => false }
    if settings.disabled || !cacheable || emits.len() > 1usize {
        return try build_llvm(loaded, output_path, checks, opt, artifact, clang)
    }
    let key = build_cache_key(loaded, output_path, artifact, debug_assertions, checked, clang, entry,
        package.options.features)
    let root_source = if loaded.paths.is_empty() { source.to_path_buf() } else { loaded.paths[0usize].source.to_path_buf() }
    let project = build_project_identity(root_source.as_path(), artifact, loaded.executable, debug_assertions, checked,
        package.options.features)
    try cached_build(loaded, output_path, checks, opt, artifact, clang, settings, package.options.cache_dir, key, project)
}
