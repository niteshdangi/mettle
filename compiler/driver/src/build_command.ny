import std.{ env, fs, io, path, process }
import std.ffi.os_str_from_text
import std.io.{ Reader, Writer }
import std.macros.format
import alloc.hash_map.Map
import alloc.string.{ String, from_text }
import alloc.vec.List
import core.cmp.Ordering
import core.text.Text
import nylon_backend_llvm.{ OptLevel, OverflowChecks, Target, hosted_target }
import nylon_foundation.{ SOURCE_BYTES, Span }
import nylon_packages.{ BlobError, CacheKey, ResolveOptions, Sha256, StoreLimits, acquire_build_lease, cache_root, commit_project, materialize_entry, write_artifact }
import nylon_pipeline.{ ModuleLink, ModuleVisibility, SourceFile, active_items, prepare_test_functions, refresh_inline_items, source_file }
import nylon_syntax.parse_expanded
import nylon_syntax.macros.Origin
import super.{ NYLON_VERSION, PackageFlags, PackageOption, entryless_option, file_identity, invalid_arguments, invalid_entryless, load_build_input_emits, package_input, report, report_module_error, standalone_entry, selected_target }
import super.artifacts.{ BuildArtifact, BuildOutput, build_llvm, build_llvm_targets, create_work_directory, remove_work_directory, resolve_tool, runtime_archive }
import super.harness
import super.sources.{ PackageSources, regular_source }

pub parent copy enum BuildCommand { Build, Run, Bench }

fn build_usage(command: BuildCommand): i32 {
    if let BuildCommand.Run = command { return invalid_arguments() }
    if let BuildCommand.Bench = command {
        io.eprint("usage: nylon bench [INPUT] [FILTER...] [--exact] [--include-ignored|--ignored] [--jobs N] [--format human|json] [build options]\n")
        return 2
    }
    io.eprint("usage: nylon build [INPUT] [-o OUTPUT] [--standalone] [--entryless|--no-entry] [--target TRIPLE] [--library-dir PATH] [--emit executable|static|shared|object|llvm|ir|package] [--cc CXX] [--profile debug|release] [--overflow-checks on|off] [--sanitize NAME] [--entry NAME] [--features a,b] [--no-default-features] [--registry PATH] [--cache-dir PATH] [--locked|--offline|--frozen]\n")
    2
}

fn sanitize_option(read bytes: [u8]): i32 {
    if bytes.is_empty() {
        io.eprint("nylon: error[option]: --sanitize requires a non-empty list [N0456]\n")
        return 2
    }
    var begin = 0usize
    var end = 0usize
    var address = false
    var undefined = false
    var thread = false
    while end <= bytes.len() {
        if end < bytes.len() && bytes[end] != b',' { end += 1usize; continue }
        let item = read bytes[begin..end]
        if item.is_empty() {
            io.eprint("nylon: error[option]: --sanitize requires a non-empty list [N0456]\n")
            return 2
        }
        if item == b"address" {
            if address { io.eprint("nylon: error[option]: duplicate sanitizer 'address' [N1315]\n"); return 2 }
            address = true
        } else if item == b"undefined" {
            if undefined { io.eprint("nylon: error[option]: duplicate sanitizer 'undefined' [N1317]\n"); return 2 }
            undefined = true
        } else if item == b"thread" {
            if thread { io.eprint("nylon: error[option]: duplicate sanitizer 'thread' [N1316]\n"); return 2 }
            thread = true
        } else {
            let name = String.from_utf8_lossy(item)
            io.eprint(f"nylon: error[option]: unknown sanitizer '{name}' [N2821]\n")
            return 2
        }
        end += 1usize
        begin = end
    }
    if undefined {
        if address || thread {
            io.eprint("nylon: error[feature]: --sanitize address/thread is not implemented for native builds [N0452]\n")
            return 1
        }
        return 0
    }
    if address && thread {
        io.eprint("nylon: error[feature]: --sanitize address and thread cannot be combined [N0450]\n")
        return 1
    }
    io.eprint("nylon: error[feature]: --sanitize address/thread is not implemented for native builds [N0452]\n")
    1
}

fn execute_artifact(read program: path.Path, read args: env.ArgsOs, first: usize): i32 throws io.Error {
    var command = process.command(program.as_os_str())
    for index in first..args.len() { command.arg(args[index].as_os_str()) }
    let status = match take capture command.status() {
        success(status) => status,
        failure(error) => {
            let reason = error.message()
            io.eprint(f"nylon: error[io]: cannot run the program: {reason} [N0878]\n")
            return 1
        }
    }
    if let present(signal) = status.signal() {
        let description = harness.signal_description(signal)
        let text = description.as_text()
        io.eprint(f"nylon: program terminated by {text}\n")
        return 128 + signal
    }
    let present(code) = status.code() else {
        io.eprint("nylon: error[io]: cannot determine program exit status [N0815]\n")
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
            io.eprint(f"nylon: error[io]: cannot create a temporary directory: {reason} [N0809]\n")
            none
        }
    }
}

fn build_and_run(read loaded: PackageSources, checks: OverflowChecks, opt: OptLevel,
    read clang: path.Path, read args: env.ArgsOs, first: usize, sanitize: bool): i32 throws io.Error {
    let present(temporary) = take create_command_directory() else { return 1 }
    let program = temporary.join("nylon-program")
    let result = capture {
        let code = try build_llvm(loaded, program.as_path(), checks, opt, BuildArtifact.Executable, clang, List<String>(), sanitize)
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
        io.eprint("nylon: error[limit]: source file with generated harness must be smaller than 4 GiB [N2515]\n")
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
        io.eprint("nylon: error[internal]: cannot parse the generated benchmark harness [N0855]\n")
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
    let program = temporary.join("nylon-program")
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
// `--cache-max-age-days` and NYLON_CACHE_LIMIT_KIB.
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

fn parse_artifact(read format: Text): BuildArtifact? {
    let bytes = format.as_bytes()
    if bytes == b"llvm" { present(BuildArtifact.Llvm) }
    else if bytes == b"object" { present(BuildArtifact.Object) }
    else if bytes == b"executable" { present(BuildArtifact.Executable) }
    else if bytes == b"static" || bytes == b"staticlib" { present(BuildArtifact.StaticLibrary) }
    else if bytes == b"shared" || bytes == b"dylib" || bytes == b"cdylib" { present(BuildArtifact.SharedLibrary) }
    else if bytes == b"ir" || bytes == b"native-ir" { present(BuildArtifact.NativeIr) }
    else if bytes == b"package" { present(BuildArtifact.Package) }
    else { none }
}

fn artifact_name(artifact: BuildArtifact): read Text from static {
    match artifact {
        BuildArtifact.Llvm => "llvm",
        BuildArtifact.Object => "object",
        BuildArtifact.Executable => "executable",
        BuildArtifact.StaticLibrary => "static",
        BuildArtifact.SharedLibrary => "shared",
        BuildArtifact.NativeIr => "ir",
        BuildArtifact.Package => "package"
    }
}

fn artifact_suffix(artifact: BuildArtifact): read Text from static {
    match artifact {
        BuildArtifact.StaticLibrary => ".a",
        BuildArtifact.SharedLibrary => ".so",
        BuildArtifact.Object => ".o",
        BuildArtifact.Llvm => ".ll",
        BuildArtifact.NativeIr => ".ir",
        BuildArtifact.Executable | BuildArtifact.Package => ""
    }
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

fn file_digest(read file: path.Path): String throws io.Error {
    var input = try fs.open(file)
    var hash = Sha256()
    var buffer = [0u8; 16384]
    loop {
        let count = try input.read_some(mut buffer)
        if count == 0usize { break }
        hash.update(buffer[..count])
    }
    hash.finish()
}

fn add_content_stamp(mut key: CacheKey, read tag: Text, read file: path.Path): Unit {
    key.add(tag.as_bytes())
    match take capture file_digest(file) {
        success(digest) => { key.add(digest.as_text().as_bytes()) },
        failure(_) => { key.add("unreadable".as_bytes()) }
    }
}

type ResolvedToolchain {
    clang: path.PathBuf?
    llvm_as: path.PathBuf?
    lld: path.PathBuf?
    llvm_split: path.PathBuf?
    archiver: path.PathBuf?
}

fn resolve_toolchain(read clang: path.Path, artifact: BuildArtifact, debug_assertions: bool): ResolvedToolchain? {
    let needs_llvm_as = match artifact {
        BuildArtifact.NativeIr => false,
        _ => true
    }
    let resolved_llvm_as = if needs_llvm_as {
        match take capture resolve_tool(path.path_from_text("llvm-as")) {
            success(tool) => present(take tool),
            failure(_) => { return none }
        }
    } else { none }
    let needs_clang = match artifact {
        BuildArtifact.NativeIr | BuildArtifact.Llvm => false,
        _ => true
    }
    let resolved_clang = if needs_clang {
        match take capture resolve_tool(clang) {
            success(tool) => present(take tool),
            failure(_) => { return none }
        }
    } else { none }
    var resolved_lld: path.PathBuf? = none
    var resolved_split: path.PathBuf? = none
    var resolved_archiver: path.PathBuf? = none
    if let present(clang_path) = resolved_clang.as_view() {
        match artifact {
            BuildArtifact.Executable | BuildArtifact.SharedLibrary => {
                if let present(tool_dir) = clang_path.parent() {
                    resolved_lld = present(tool_dir.join("ld.lld"))
                    if debug_assertions { resolved_split = present(tool_dir.join("llvm-split")) }
                }
            },
            BuildArtifact.StaticLibrary => {
                var chosen: path.PathBuf? = none
                if let present(tool_dir) = clang_path.parent() {
                    let candidate = tool_dir.join("llvm-ar")
                    if let success(true) = capture regular_source(candidate.as_path()) {
                        chosen = present(take candidate)
                    }
                }
                if chosen.is_none() {
                    match take capture resolve_tool(path.path_from_text("ar")) {
                        success(ar) => { chosen = present(take ar) },
                        failure(_) => {}
                    }
                }
                resolved_archiver = take chosen
            },
            _ => {}
        }
    }
    present(ResolvedToolchain(take resolved_clang, take resolved_llvm_as, take resolved_lld, take resolved_split, take resolved_archiver))
}

fn add_tool_stamp(mut key: CacheKey, read tag: Text, read tool: path.Path): Unit {
    key.add(tag.as_bytes())
    key.add(tool.as_os_str().as_bytes())
    match take capture fs.canonicalize(tool) {
        success(canonical) => {
            key.add("canonical".as_bytes())
            key.add(canonical.as_os_str().as_bytes())
        },
        failure(_) => { key.add("uncanonicalized".as_bytes()) }
    }
    add_stamp(mut key, "meta", tool)
}

fn add_usize(mut key: CacheKey, value: usize): Unit {
    key.add((value as u64).to_be_bytes())
}

fn add_u32(mut key: CacheKey, value: u32): Unit {
    key.add(value.to_be_bytes())
}

fn add_span(mut key: CacheKey, span: Span): Unit {
    add_u32(mut key, span.source)
    add_u32(mut key, span.begin)
    add_u32(mut key, span.end)
}

fn compare_bytes(read left: [u8], read right: [u8]): Ordering {
    let limit = if left.len() < right.len() { left.len() } else { right.len() }
    for i in 0usize..limit {
        if left[i] < right[i] { return Ordering.Less }
        if left[i] > right[i] { return Ordering.Greater }
    }
    if left.len() < right.len() { Ordering.Less }
    else if left.len() > right.len() { Ordering.Greater }
    else { Ordering.Equal }
}

fn add_mount_map(mut key: CacheKey, read tag: Text, read entries: Map<List<u8>, usize>): Unit {
    var names = List<List<u8>>()
    for name in entries.keys() { names.push(name.as_slice().to_vec()) }
    names.as_mut_slice().sort_unstable_by(fn(read left: List<u8>, read right: List<u8>): Ordering {
        compare_bytes(left.as_slice(), right.as_slice())
    })
    key.add(tag.as_bytes())
    add_usize(mut key, names.len())
    for name in names.as_slice() {
        key.add(name.as_slice())
        if let present(target) = entries.get(name) { add_usize(mut key, *target) }
    }
}

fn visibility_tag(visibility: ModuleVisibility): u8 {
    match visibility {
        ModuleVisibility.Private => 0u8,
        ModuleVisibility.Parent => 1u8,
        ModuleVisibility.Internal => 2u8,
        ModuleVisibility.Public => 3u8
    }
}

fn add_module_links(mut key: CacheKey, read modules: Map<List<u8>, ModuleLink>): Unit {
    var names = List<List<u8>>()
    for name in modules.keys() { names.push(name.as_slice().to_vec()) }
    names.as_mut_slice().sort_unstable_by(fn(read left: List<u8>, read right: List<u8>): Ordering {
        compare_bytes(left.as_slice(), right.as_slice())
    })
    add_usize(mut key, names.len())
    for name in names.as_slice() {
        key.add(name.as_slice())
        if let present(link) = modules.get(name) {
            let item = *link
            add_usize(mut key, item.index)
            key.add([visibility_tag(item.visibility)])
        }
    }
}

fn add_source_content(mut key: CacheKey, read loaded: PackageSources, index: usize): Unit {
    let bytes = source_file(loaded.sources, index).bytes.as_slice()
    key.add("source-bytes".as_bytes())
    key.add(bytes)
    let expansion = read loaded.paths[index].expansion
    if !expansion.origins.is_empty() {
        key.add("expansion-bytes".as_bytes())
        key.add(expansion.bytes.as_slice())
        key.add("expansion-origins".as_bytes())
        add_usize(mut key, expansion.origins.len())
        for origin in expansion.origins.as_slice() {
            add_usize(mut key, origin.start)
            add_span(mut key, origin.spelling)
            if let present(invocation) = origin.invocation {
                key.add([1u8])
                add_span(mut key, invocation)
            } else {
                key.add([0u8])
            }
            key.add([if origin.reference { 1u8 } else { 0u8 }])
        }
    }
}

fn build_cache_key(read loaded: PackageSources, read output: path.Path, artifact: BuildArtifact,
    debug_assertions: bool, checked: bool, read toolchain: ResolvedToolchain, read entry: Text,
    read features: List<String>, sanitize: bool): String {
    var key = CacheKey("nylon-native-build-key-3")
    key.add(NYLON_VERSION.as_bytes())
    if !loaded.sources.is_empty() { key.add(loaded.sources[0usize].target_facts().triple.as_bytes()) }
    let sanitizer = if sanitize { "ubsan" } else { "no-ubsan" }
    key.add(sanitizer.as_bytes())
    match take capture env.current_exe() {
        success(executable) => { add_stamp(mut key, "compiler", executable.as_path()) },
        failure(_) => { key.add("compiler unknown".as_bytes()) }
    }
    if let BuildArtifact.Executable | BuildArtifact.SharedLibrary = artifact {
        let target = if loaded.sources.is_empty() { hosted_target() } else { loaded.sources[0usize].target_facts() }
        match take capture runtime_archive(target) {
            success(runtime) => {
                key.add("runtime".as_bytes())
                key.add(runtime.as_os_str().as_bytes())
                add_tool_stamp(mut key, "runtime-file", runtime.as_path())
                add_content_stamp(mut key, "runtime-content", runtime.as_path())
            },
            failure(_) => { key.add("runtime unknown".as_bytes()) }
        }
    }
    key.add(artifact_name(artifact).as_bytes())
    if let BuildArtifact.Executable | BuildArtifact.SharedLibrary = artifact {
        key.add("link-libraries".as_bytes())
        add_usize(mut key, loaded.link_libraries.len())
        for library in loaded.link_libraries.as_slice() { key.add(library.as_text().as_bytes()) }
    }
    let kind = if loaded.executable { "executable" } else { "library" }
    key.add(kind.as_bytes())
    let profile = if debug_assertions { "debug" } else { "release" }
    key.add(profile.as_bytes())
    let overflow = if checked { "checks" } else { "wrap" }
    key.add(overflow.as_bytes())
    if let present(tool) = toolchain.clang.as_view() { add_tool_stamp(mut key, "clang", tool.as_path()) }
    if let present(tool) = toolchain.llvm_as.as_view() {
        add_tool_stamp(mut key, "llvm-as", tool.as_path())
        add_content_stamp(mut key, "llvm-as-content", tool.as_path())
    }
    if let present(tool) = toolchain.lld.as_view() { add_tool_stamp(mut key, "ld.lld", tool.as_path()) }
    if let present(tool) = toolchain.llvm_split.as_view() { add_tool_stamp(mut key, "llvm-split", tool.as_path()) }
    if let present(tool) = toolchain.archiver.as_view() { add_tool_stamp(mut key, "archiver", tool.as_path()) }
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
    key.add("mounts".as_bytes())
    add_usize(mut key, loaded.mounts.len())
    for package_index in 0usize..loaded.mounts.len() {
        add_usize(mut key, package_index)
        add_mount_map(mut key, "package-mounts", read loaded.mounts[package_index])
    }
    add_mount_map(mut key, "libraries", read loaded.libraries)
    key.add("modules".as_bytes())
    add_usize(mut key, loaded.sources.len())
    for index in 0usize..loaded.sources.len() {
        let mod_item = read loaded.sources[index]
        key.add("module".as_bytes())
        add_usize(mut key, index)
        add_usize(mut key, mod_item.package_index)
        add_usize(mut key, mod_item.file)
        if let present(parent) = mod_item.parent {
            key.add([1u8])
            add_usize(mut key, parent)
        } else {
            key.add([0u8])
        }
        add_module_links(mut key, read mod_item.modules)
        if index < loaded.paths.len() {
            let source = loaded.paths[index].source.as_os_str().as_bytes()
            key.add("source".as_bytes())
            key.add(source)
            if mod_item.file == index && mod_item.content.is_present() {
                add_source_content(mut key, loaded, index)
            }
        }
    }
    (take key).finish()
}

// One project per root source and output-affecting configuration: a newer
// build of it releases the entries of the build it replaces.
fn build_project_identity(read root: path.Path, artifact: BuildArtifact, executable: bool,
    debug_assertions: bool, checked: bool, read features: List<String>, sanitize: bool, target: Target): String {
    var key = CacheKey("nylon-native-project-1")
    key.add(root.as_os_str().as_bytes())
    key.add(target.triple.as_bytes())
    let sanitizer = if sanitize { "ubsan" } else { "no-ubsan" }
    key.add(sanitizer.as_bytes())
    let profile = if debug_assertions { "debug" } else { "release" }
    key.add(profile.as_bytes())
    key.add(artifact_name(artifact).as_bytes())
    let kind = if executable { "executable" } else { "library" }
    key.add(kind.as_bytes())
    let overflow = if checked { "checks" } else { "wrap" }
    key.add(overflow.as_bytes())
    for feature in features.as_slice() { key.add(feature.as_text().as_bytes()) }
    (take key).finish()
}

fn commit_cache_project(read root: path.Path, read project: String, read loaded: PackageSources,
    read key: String, read settings: CacheSettings): Unit {
    let source = if loaded.paths.is_empty() { path.path_from_text("").to_path_buf() }
        else { loaded.paths[0usize].source.to_path_buf() }
    let limits = StoreLimits(settings.limit_kib * 1024u64, settings.max_age_days)
    var keys = List<String>()
    keys.push(from_text(key.as_text()))
    match take capture commit_project(root, project.as_text(), source.as_path(), keys.as_slice(), limits, key.as_text()) {
        success(notes) => {
            if settings.explain {
                for note in notes.as_slice() {
                    let text = note.as_text()
                    io.eprint(f"nylon: cache {text}\n")
                }
            }
        },
        failure(_) => {}
    }
}

fn cached_build(read loaded: PackageSources, read output: path.Path, checks: OverflowChecks, opt: OptLevel,
    artifact: BuildArtifact, read clang: path.Path, read settings: CacheSettings, read directory: path.PathBuf?,
    read key: String, read project: String, sanitize: bool): i32 throws io.Error {
    let present(root) = take cache_root(directory) else {
        return try build_llvm(loaded, output, checks, opt, artifact, clang, List<String>(), sanitize)
    }
    let short = key.as_text().split_at(12usize).0
    let lease = match take capture acquire_build_lease(root.as_path(), key.as_text()) {
        success(held) => present(take held),
        failure(_) => none
    }
    if lease.is_none() {
        if settings.explain { io.eprint("nylon: cache unavailable: could not acquire build lease\n") }
        return try build_llvm(loaded, output, checks, opt, artifact, clang, List<String>(), sanitize)
    }
    match take capture materialize_entry(root.as_path(), key.as_text(), output) {
        success(true) => {
            if settings.explain { io.eprint(f"nylon: cache hit {short}: compile and link skipped\n") }
            commit_cache_project(root.as_path(), project, loaded, key, settings)
            return 0
        },
        success(false) => {
            if settings.explain { io.eprint(f"nylon: cache miss {short}\n") }
        },
        failure(BlobError.Corrupt) => {
            if settings.explain { io.eprint(f"nylon: cache entry corrupt, rebuilding {short}\n") }
        },
        failure(_) => {
            if settings.explain { io.eprint(f"nylon: cache miss {short}\n") }
        }
    }
    let status = try build_llvm(loaded, output, checks, opt, artifact, clang, List<String>(), sanitize)
    if status != 0 { return status }
    let executable = if let BuildArtifact.Executable = artifact { true } else { false }
    let stored = match take capture write_artifact(root.as_path(), key.as_text(), output, executable) {
        success(_) => true,
        failure(_) => false
    }
    if settings.explain {
        if stored { io.eprint(f"nylon: cache stored {short}\n") }
        else { io.eprint(f"nylon: cache could not store {short}\n") }
    }
    if stored {
        commit_cache_project(root.as_path(), project, loaded, key, settings)
    }
    0
}

fn default_output(read source: path.Path): path.PathBuf throws io.Error {
    let absolute = try fs.canonicalize(source)
    let root = if source.is_dir() { absolute.as_path() } else { absolute.parent().or_panic() }
    let name = if package_input(source) { root.file_name() } else { absolute.file_stem() }
    let present(filename) = name else { throw io.from_kind(io.ErrorKind.InvalidInput) }
    let build = root.join("build")
    let owned = build.join("nylon")
    let bin = owned.join("bin")
    let output = bin.join(path.path_from_os_str(filename))
    for part in [build.as_path(), owned.as_path(), bin.as_path(), output.as_path()] {
        match take capture fs.symlink_metadata(part) {
            success(metadata) => {
                if metadata.is_symlink() { throw io.from_kind(io.ErrorKind.InvalidInput) }
            },
            failure(error) => {
                if !error.kind().is(io.ErrorKind.NotFound) { throw error }
            }
        }
    }
    try fs.create_dir_all(bin)
    take output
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
    var target = hosted_target()
    var entryless = false
    var override_checks: bool? = none
    var sanitize = false
    var package = PackageFlags(none, ResolveOptions(), false)
    var bench_options = harness.BenchOptions(List<List<u8>>(), false, false, false, false, 1usize)
    var settings = CacheSettings(false, false, 0u64, 30u64)
    if let present(configured) = take env.var_os(os_str_from_text("NYLON_CACHE_LIMIT_KIB")) {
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
        } else if entryless_option(option) {
            if transient || entryless { return build_usage(command) }
            entryless = true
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
            let present(selected) = selected_target(args[index].as_os_str()) else { return 1 }
            target = selected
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
        } else if option.same(os_str_from_text("--sanitize")) {
            if bench {
                io.eprint("nylon: error[option]: --sanitize is supported only by build and run [N0453]\n")
                return 2
            }
            if sanitize {
                io.eprint("nylon: error[option]: duplicate --sanitize option [N1241]\n")
                return 2
            }
            index += 1usize
            if index == args.len() {
                io.eprint("nylon: error[option]: --sanitize requires a non-empty list [N0456]\n")
                return 2
            }
            let status = sanitize_option(args[index].as_os_str().as_bytes())
            if status != 0 { return status }
            sanitize = true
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
    if bench_options.include_ignored && bench_options.only_ignored { return build_usage(command) }
    if (execute || bench) && !target.is_hosted() {
        io.eprint("nylon: error[feature]: running or benchmarking a cross-target program is unsupported [N2479]\n")
        return 1
    }
    if !target.native() {
        io.eprint("nylon: error[feature]: native code generation supports only Linux targets [N2171]\n")
        return 1
    }
    let source = if let present(selected) = input { path.path_from_os_str(args[selected].as_os_str()) }
        else { path.path_from_text(".") }
    if entryless && package_input(source) { return invalid_entryless() }
    if package.package_only && !package_input(source) {
        io.eprint("nylon: error[package]: --entry, --no-default-features, --registry, --locked, --offline and --frozen need a package directory or nylon.pkg [N0444]\n")
        return 2
    }
    let library_buf = if let present(index) = libraries { path.path_from_os_str(args[index].as_os_str()).to_path_buf() }
        else { super.default_library_dir() }
    let library_dir = library_buf.as_path()
    let debug_assertions = debug.or(!bench)
    let entry = if let present(selected) = package.entry { args[selected].as_os_str().to_str().or_panic() } else { "main" }
    package.options.include_dev = bench
    var emits = List<String>()
    let present(loaded_input) = take try load_build_input_emits(source, entry, package.options, library_dir, debug_assertions, mut emits, bench, target) else { return 1 }
    var loaded = take loaded_input
    let checked = if let present(value) = override_checks { value } else { debug_assertions }
    let checks = if checked { OverflowChecks.On } else { OverflowChecks.Off }
    let opt = if debug_assertions { OptLevel.Debug } else { OptLevel.Release }
    let clang = if let present(tool) = cc { path.path_from_os_str(args[tool].as_os_str()) }
        else { path.path_from_text("clang++") }
    if execute { return try build_and_run(loaded, checks, opt, clang, args, first, sanitize) }
    if bench { return try build_and_bench(take loaded, checks, opt, clang, debug_assertions, bench_options) }
    var requested = List<BuildArtifact>()
    if let present(selected) = emit {
        requested.push(selected)
    } else if !emits.is_empty() {
        for format in emits.as_slice() {
            let present(parsed) = parse_artifact(format.as_text()) else {
                let name = format.as_text()
                io.eprint(f"nylon: error[package]: unsupported emit format '{name}' [N2926]\n")
                return 1
            }
            requested.push(parsed)
        }
    } else {
        requested.push(if loaded.executable { BuildArtifact.Executable } else { BuildArtifact.StaticLibrary })
    }
    if !package_input(source), requested.len() == 1usize {
        match requested[0usize] {
            BuildArtifact.StaticLibrary | BuildArtifact.SharedLibrary | BuildArtifact.Package => {
                loaded.executable = false
            },
            BuildArtifact.Llvm | BuildArtifact.NativeIr | BuildArtifact.Object => {
                loaded.executable = standalone_entry(loaded, entryless)
            },
            BuildArtifact.Executable => {
                if entryless {
                    io.eprint("nylon: error[package]: --entryless cannot emit an executable [N0446]\n")
                    return 1
                }
            }
        }
    }
    let destination = if let present(selected) = output { path.path_from_os_str(args[selected].as_os_str()).to_path_buf() }
        else { try default_output(source) }
    let output_path = destination.as_path()
    var targets = List<BuildOutput>()
    var outputs = List<path.PathBuf>()
    if requested.len() > 1usize {
        for artifact in requested.as_slice() {
            var named = output_path.as_os_str().as_bytes().to_vec()
            named.extend_from_slice(artifact_suffix(artifact).as_bytes())
            let dest = path.path_buf_from_bytes(named.as_slice())
            outputs.push(dest.to_path_buf())
            targets.push(BuildOutput(artifact, take dest))
        }
    } else {
        outputs.push(output_path.to_path_buf())
        targets.push(BuildOutput(requested[0usize], output_path.to_path_buf()))
    }
    if output_overwrites_source(loaded, outputs) {
        io.eprint("nylon: error[io]: output would overwrite the source [N2285]\n")
        return 1
    }
    if targets.len() > 1usize {
        return try build_llvm_targets(loaded, targets.as_slice(), checks, opt, clang, List<String>(), sanitize)
    }
    let artifact = targets[0usize].artifact
    let cacheable = match artifact { BuildArtifact.Executable | BuildArtifact.Object => true, _ => false }
    if settings.disabled || !cacheable {
        return try build_llvm(loaded, output_path, checks, opt, artifact, clang, List<String>(), sanitize)
    }
    let present(toolchain) = take resolve_toolchain(clang, artifact, debug_assertions) else {
        return try build_llvm(loaded, output_path, checks, opt, artifact, clang, List<String>(), sanitize)
    }
    let active_clang = if let present(tool) = toolchain.clang.as_view() { tool.to_path_buf() } else { clang.to_path_buf() }
    let key = build_cache_key(loaded, output_path, artifact, debug_assertions, checked, toolchain, entry,
        package.options.features, sanitize)
    let root_source = if loaded.paths.is_empty() { source.to_path_buf() } else { loaded.paths[0usize].source.to_path_buf() }
    let project = build_project_identity(root_source.as_path(), artifact, loaded.executable, debug_assertions, checked,
        package.options.features, sanitize, target)
    try cached_build(loaded, output_path, checks, opt, artifact, active_clang.as_path(), settings, package.options.cache_dir, key, project, sanitize)
}
