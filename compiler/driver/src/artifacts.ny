import super.diagnostic_codes
import std.{ env, fs, io, path, process, sys }
import std.ffi.{ OsStr, os_str_from_text }
import std.io.Writer
import std.macros.format
import alloc.string.{ String, from_text, new }
import alloc.vec.List
import nylon_backend_llvm.{ CallerSite, EmitError, LinkError, OptLevel, OverflowChecks, Target, caller_spans, compile_object, compile_shared_library, compile_static_library, emit_error_location, emit_error_message, emit_ir, hosted_target, link_executable, sanitizer_spans }
import nylon_foundation.Span
import nylon_pipeline.{ ReportedError, compile_modules_reporting, source_file }
import nylon_syntax.macros.Origin
import super.native_ir.format_native_ir
import super.{ line_starts, report_compile_errors, write_mapped_issue }
import super.sources.{ PackageSources, regular_source }

pub parent copy enum BuildArtifact { Llvm, Object, Executable, StaticLibrary, SharedLibrary, NativeIr, Package }

pub parent type BuildOutput {
    pub parent artifact: BuildArtifact
    pub parent path: path.PathBuf
}

pub parent fn resolve_tool(read tool: path.Path): path.PathBuf throws io.Error {
    let parent = tool.parent()
    if let present(directory) = parent, !directory.as_os_str().is_empty() {
        let absolute = if tool.is_absolute() { tool.to_path_buf() }
            else { (try env.current_dir()).join(tool) }
        if try regular_source(absolute.as_path()) { return absolute }
        throw io.from_kind(io.ErrorKind.NotFound)
    }
    if let present(search) = take env.var_os(os_str_from_text("PATH")) {
        for directory in env.split_paths(search.as_os_str()) {
            let candidate = directory.join(tool)
            if try regular_source(candidate.as_path()) {
                return if candidate.is_absolute() { take candidate }
                    else { (try env.current_dir()).join(candidate) }
            }
        }
    }
    throw io.from_kind(io.ErrorKind.NotFound)
}

fn report_tool_error(take error: LinkError, artifact: BuildArtifact): Unit {
    let (phase, output, tool) = match artifact {
        BuildArtifact.Object | BuildArtifact.Package => ("backend", "emit native object", "object compiler"),
        BuildArtifact.StaticLibrary => ("link", "emit static library", "archiver"),
        BuildArtifact.SharedLibrary => ("link", "emit shared library", "linker"),
        _ => ("link", "link native executable", "linker")
    }
    match take error {
        LinkError.UnsupportedHost => io.eprint(f"nylon: error[feature]: cannot {output} outside a Linux x86-64 host [N0792]\n"),
        LinkError.UnsupportedTarget => io.eprint(f"nylon: error[feature]: cannot {output} for a cross-target without a target runtime and linker [N0791]\n"),
        LinkError.Io(error) => {
            let reason = error.message()
            io.eprint(f"nylon: error[{phase}]: cannot {output}: {reason} [N3014]\n")
        },
        LinkError.Failed(status) => {
            io.eprint(f"nylon: error[{phase}]: native {tool} failed: {status} [N3015]\n")
        }
    }
}

fn report_emit_error(read loaded: PackageSources, error: EmitError): Unit throws io.Error {
    let message = emit_error_message(error)
    if let present(at) = emit_error_location(error), (at.source as usize) < loaded.paths.len() {
        let module_path = read loaded.paths[at.source as usize]
        if !module_path.source.as_os_str().is_empty() && (at.source as usize) < loaded.sources.len() {
            let file = loaded.sources[at.source as usize].file
            if file < loaded.sources.len() && loaded.sources[file].content.is_present() {
                let source = source_file(loaded.sources, at.source as usize)
                let origins = module_path.expansion.origins.as_slice()
                let bytes = if origins.is_empty() { source.bytes.as_slice() } else { module_path.expansion.bytes.as_slice() }
                if (at.begin as usize) <= bytes.len() && (origins.is_empty() || origins[0usize].start <= (at.begin as usize)) {
                    var out = io.buf_writer(io.stderr())
                    try write_mapped_issue(mut out, module_path.source.as_path(), bytes, line_starts(bytes),
                        origins, at.begin as usize, "backend", message)
                    try out.flush()
                    return
                }
            }
        }
    }
    let code = diagnostic_codes.lookup("backend", message)
    io.eprint(f"nylon: error[backend]: {message} [{code}]\n")
}

pub parent fn runtime_archive(target: Target = hosted_target()): path.PathBuf throws io.Error {
    if !target.is_hosted() {
        if !target.native() { throw io.from_kind(io.ErrorKind.Unsupported) }
        let present(configured) = take env.var_os(os_str_from_text("NYLON_RUNTIME_AARCH64")) else {
            throw io.from_kind(io.ErrorKind.NotFound)
        }
        return path.path_from_os_str(configured.as_os_str()).to_path_buf()
    }
    if let present(configured) = take env.var_os(os_str_from_text("NYLON_RUNTIME")) {
        return path.path_from_os_str(configured.as_os_str()).to_path_buf()
    }

    let executable = try env.current_exe()
    executable.parent().or_panic().join("libnylon_runtime.a")
}

fn loaded_target(read loaded: PackageSources): Target {
    if loaded.sources.is_empty() { hosted_target() } else { loaded.sources[0usize].target_facts() }
}

fn require_runtime(target: Target): path.PathBuf? {
    let runtime = match take capture runtime_archive(target) {
        success(runtime) => take runtime,
        failure(error) => {
            let reason = error.message()
            if !target.is_hosted() && error.kind().is(io.ErrorKind.NotFound) {
                io.eprint("nylon: error[link]: cross-target runtime archive not found; set NYLON_RUNTIME_AARCH64 to the target archive [N1153]\n")
            } else { io.eprint(f"nylon: error[link]: cannot locate the runtime archive: {reason} [N0845]\n") }
            return none
        }
    }
    match take capture fs.metadata(runtime.as_path()) {
        success(info) => {
            if info.is_file() { return present(take runtime) }
            let shown = runtime.display()
            io.eprint(f"nylon: error[link]: runtime archive is not a regular file: {shown} [N2480]\n")
        },
        failure(error) => {
            let reason = error.message()
            let shown = runtime.display()
            if error.kind().is(io.ErrorKind.NotFound) || error.kind().is(io.ErrorKind.NotADirectory) {
                io.eprint(f"nylon: error[link]: runtime archive not found: {shown} [N2481]\n")
            } else {
                io.eprint(f"nylon: error[link]: cannot access runtime archive {shown}: {reason} [N0794]\n")
            }
        }
    }
    none
}

fn push_u32_le(mut out: List<u8>, value: usize): Unit {
    let v = value as u32
    out.push((v & 255u32) as u8)
    out.push(((v >> 8u32) & 255u32) as u8)
    out.push(((v >> 16u32) & 255u32) as u8)
    out.push(((v >> 24u32) & 255u32) as u8)
}

fn push_section(mut out: List<u8>, read bytes: [u8]): Unit {
    push_u32_le(mut out, bytes.len())
    out.extend_from_slice(bytes)
}

fn write_package_archive(read destination: path.Path, read loaded: PackageSources,
    read native_ir: [u8], read object_bytes: [u8]): Unit throws io.Error {
    var out = List<u8>()
    push_section(mut out, "nylon-pkg-1".as_bytes())
    var source_count = 0usize
    for item in loaded.paths.as_slice() {
        if !item.source.as_os_str().is_empty() { source_count += 1usize }
    }
    push_u32_le(mut out, source_count)
    for item in loaded.paths.as_slice() {
        if !item.source.as_os_str().is_empty() {
            push_section(mut out, item.source.as_os_str().as_bytes())
        }
    }
    push_section(mut out, native_ir)
    push_section(mut out, object_bytes)
    var handle = try fs.create_new(destination)
    try handle.write_all(out.as_slice())
    try handle.sync_all()
}

fn effective_libraries(read loaded: PackageSources, read explicit: List<String>): List<String> {
    var libraries = List<String>()
    for library in loaded.link_libraries.as_slice() { libraries.push(from_text(library.as_text())) }
    for library in explicit.as_slice() {
        var found = false
        for existing in libraries.as_slice() {
            if existing.as_text() == library.as_text() { found = true; break }
        }
        if !found { libraries.push(from_text(library.as_text())) }
    }
    libraries
}

fn stage_artifact(read temporary: path.Path, read output: path.Path, read bytes: [u8],
    read native_ir: [u8], read loaded: PackageSources, opt: OptLevel,
    artifact: BuildArtifact, read clang: path.Path, read libraries: List<String>, sanitize: bool): bool throws io.Error {
    if let BuildArtifact.NativeIr = artifact {
        let staged = temporary.join("module.ir")
        {
            var handle = try fs.create_new(staged)
            try handle.write_all(bytes)
            try handle.sync_all()
        }
        try fs.rename(staged, output)
        return true
    }
    let ir = temporary.join("module.ll")
    {
        var handle = try fs.create_new(ir)
        try handle.write_all(bytes)
        try handle.sync_all()
    }
    let verifier_path = match take capture resolve_tool(path.path_from_text("llvm-as")) {
        success(tool) => take tool,
        failure(error) => {
            if error.kind().is(io.ErrorKind.NotFound) {
                io.eprint("nylon: error[backend]: cannot verify or publish build output: LLVM verifier 'llvm-as' not found on PATH [N0887]\n")
            } else {
                let reason = error.message()
                io.eprint(f"nylon: error[backend]: cannot resolve LLVM verifier 'llvm-as': {reason} [N0872]\n")
            }
            return false
        }
    }
    var verifier = process.command(verifier_path.as_os_str())
    verifier.arg_text("--disable-output")
    verifier.arg(ir.as_os_str())
    let status = match take capture verifier.status() {
        success(status) => status,
        failure(error) => {
            let reason = error.message()
            io.eprint(f"nylon: error[backend]: cannot run LLVM verifier 'llvm-as': {reason} [N0877]\n")
            return false
        }
    }
    if !status.succeeded() {
        io.eprint(f"nylon: error[backend]: LLVM rejected the generated module (llvm-as: {status}) [N0504]\n")
        return false
    }
    if let BuildArtifact.Llvm = artifact {
        try fs.rename(ir, output)
        return true
    }
    let program = temporary.join("artifact")
    let tool = match take capture resolve_tool(clang) {
        success(tool) => take tool,
        failure(error) => {
            report_tool_error(LinkError.Io(take error), artifact)
            return false
        }
    }
    if let BuildArtifact.Package = artifact {
        let obj = temporary.join("package.o")
        let built = capture compile_object(tool.as_path(), ir.as_path(), obj.as_path(), opt, loaded_target(loaded))
        match take built {
            success(_) => {},
            failure(error) => {
                report_tool_error(take error, artifact)
                return false
            }
        }
        let object_bytes = try fs.read_bytes(obj)
        try write_package_archive(program.as_path(), loaded, native_ir, object_bytes.as_slice())
        try fs.rename(program, output)
        return true
    }
    let built = match artifact {
        BuildArtifact.Object => capture compile_object(tool.as_path(), ir.as_path(), program.as_path(), opt, loaded_target(loaded)),
        BuildArtifact.StaticLibrary => capture compile_static_library(tool.as_path(), ir.as_path(), program.as_path(), opt, loaded_target(loaded)),
        BuildArtifact.SharedLibrary => {
            let present(runtime) = take require_runtime(loaded_target(loaded)) else { return false }
            let selected = effective_libraries(loaded, libraries)
            capture compile_shared_library(tool.as_path(), ir.as_path(), program.as_path(), runtime.as_path(), opt, selected, sanitize, loaded_target(loaded))
        },
        _ => {
            let present(runtime) = take require_runtime(loaded_target(loaded)) else { return false }
            let selected = effective_libraries(loaded, libraries)
            capture link_executable(tool.as_path(), ir.as_path(), program.as_path(), runtime.as_path(), opt, selected, sanitize, loaded_target(loaded))
        }
    }
    match take built {
        success(_) => {},
        failure(error) => {
            report_tool_error(take error, artifact)
            return false
        }
    }
    try fs.rename(program, output)
    true
}

pub parent fn create_work_directory(read directory: path.Path, read reserved: OsStr): path.PathBuf throws io.Error {
    let pid = process.id()
    var nonce = 0u64
    var builder = fs.dir_builder()
    builder.mode(448u32)
    loop {
        let name = format(f".nylon-llvm-{pid}-{nonce}.tmp")
        nonce += 1u64
        if reserved.same(os_str_from_text(name.as_text())) { continue }
        let temporary = directory.join(name.as_text())
        match take capture builder.create(temporary) {
            success(_) => { return take temporary },
            failure(error) => {
                if error.kind().is(io.ErrorKind.AlreadyExists) { continue }
                throw error
            }
        }
    }
}

pub parent fn remove_work_directory(read directory: path.Path): Unit {
    match take capture fs.remove_dir_all(directory) {
        success(_) => {},
        failure(error) => {
            let reason = error.message()
            io.eprint(f"nylon: warning[io]: cannot remove temporary directory: {reason}\n")
        }
    }
}

fn publish_artifact(read output: path.Path, read bytes: [u8], read native_ir: [u8],
    read loaded: PackageSources, opt: OptLevel, artifact: BuildArtifact,
    read clang: path.Path, read libraries: List<String>, sanitize: bool): i32 throws io.Error {
    let present(filename) = output.file_name() else {
        io.eprint("nylon: error[io]: build output must be a file path [N0751]\n")
        return 1
    }
    let parent = output.parent().or_panic()
    let directory = if parent.as_os_str().is_empty() { path.path_from_text(".") } else { parent }
    let temporary = try create_work_directory(directory, filename)
    let result = capture stage_artifact(temporary.as_path(), output, bytes, native_ir, loaded, opt, artifact, clang, libraries, sanitize)
    remove_work_directory(temporary.as_path())
    match take result {
        failure(error) => {
            let reason = error.message()
            io.eprint(f"nylon: error[io]: cannot verify or publish build output: {reason} [N0886]\n")
            1
        },
        success(published) => {
            if published { 0 } else { 1 }
        }
    }
}

type DebugPositions { lines: List<usize>; continuations: List<usize> }

fn debug_positions(read bytes: [u8]): DebugPositions {
    var lines = List<usize>()
    var continuations = List<usize>()
    lines.push(0usize)
    for index in 0usize..bytes.len() {
        let byte = bytes[index]
        let crlf = byte == b'\n' && index > 0usize && bytes[index - 1usize] == b'\r'
        if byte == b'\r' || (byte == b'\n' && !crlf) { lines.push(index + 1usize) }
        else if crlf || (byte & 192u8) == 128u8 { continuations.push(index) }
    }
    DebugPositions(take lines, take continuations)
}

fn resolve_caller_sites(read loaded: PackageSources, read spans: List<Span>): (List<List<u8>>, List<CallerSite>) throws EmitError {
    var paths = List<List<u8>>()
    var positions = List<DebugPositions>()
    var sites = List<CallerSite>()
    if spans.is_empty() { return (take paths, take sites) }
    for _ in 0usize..loaded.paths.len() {
        paths.push(List<u8>())
        positions.push(DebugPositions(List<usize>(), List<usize>()))
    }
    for span in spans.as_slice() {
        let source = span.source as usize
        if source >= loaded.paths.len() || source >= loaded.sources.len() { throw EmitError.MissingCallerSite(span) }
        let module_path = read loaded.paths[source]
        let origins = module_path.expansion.origins.as_slice()
        var offset = span.begin as usize
        if !origins.is_empty() {
            let index = origins.partition_point(fn(read origin: Origin): bool { origin.start <= offset })
            if index == 0usize { throw EmitError.MissingCallerSite(span) }
            let origin = origins[index - 1usize]
            if let present(invocation) = origin.invocation {
                if invocation.source != span.source { throw EmitError.MissingCallerSite(span) }
                offset = invocation.begin as usize
            } else {
                if origin.spelling.source != span.source { throw EmitError.MissingCallerSite(span) }
                offset = origin.spelling.begin as usize + if origin.spelling.begin == origin.spelling.end {
                    0usize
                } else { offset - origin.start }
            }
        }
        let bytes = if origins.is_empty() {
            let file = loaded.sources[source].file
            if file >= loaded.sources.len() || loaded.sources[file].content.is_none() { throw EmitError.MissingCallerSite(span) }
            source_file(loaded.sources, source).bytes.as_slice()
        } else { module_path.expansion.bytes.as_slice() }
        if offset > bytes.len() { throw EmitError.MissingCallerSite(span) }
        if positions[source].lines.is_empty() {
            paths[source] = module_path.source.as_os_str().as_bytes().to_vec()
            positions[source] = debug_positions(bytes)
        }
        let item = read positions[source]
        let line = item.lines.as_slice().partition_point(fn(read start: usize): bool { start <= offset })
        let start = item.lines[line - 1usize]
        let first = item.continuations.as_slice().partition_point(fn(read byte: usize): bool { byte < start })
        let last = item.continuations.as_slice().partition_point(fn(read byte: usize): bool { byte < offset })
        sites.push(CallerSite(span, line, 1usize + offset - start - (last - first)))
    }
    (take paths, take sites)
}

pub parent fn build_llvm_targets(read loaded: PackageSources, read targets: [BuildOutput], checks: OverflowChecks,
    opt: OptLevel, read clang: path.Path, read libraries: List<String> = List<String>(), sanitize: bool = false): i32 throws io.Error {
    for target in targets {
        if !loaded.executable, let BuildArtifact.Executable = target.artifact {
            io.eprint("nylon: error[package]: a library entry cannot emit an executable [N0559]\n")
            return 1
        }
    }
    if targets.is_empty() { return 0 }
    var detail = alloc.string.from_text("")
    var extra = List<ReportedError>()
    let verified = match take capture compile_modules_reporting(loaded.sources, loaded.mounts, loaded.executable, mut detail, mut extra, loaded.libraries) {
        success(verified) => take verified,
        failure(error) => { return try report_compile_errors(loaded, error, detail.as_text(), extra) }
    }
    var needs_native_ir = false
    var needs_llvm = false
    for target in targets {
        match target.artifact {
            BuildArtifact.NativeIr => { needs_native_ir = true },
            BuildArtifact.Package => {
                needs_native_ir = true
                needs_llvm = true
            },
            _ => { needs_llvm = true }
        }
    }
    let native_ir = if needs_native_ir { format_native_ir(verified) } else { new() }
    let ir = if needs_llvm {
        var spans = caller_spans(verified)
        if sanitize {
            for span in sanitizer_spans(verified, checks).as_slice() { spans.push(span) }
        }
        let (paths, sites) = match take capture resolve_caller_sites(loaded, spans) {
            success(resolved) => take resolved,
            failure(error) => {
                try report_emit_error(loaded, error)
                return 1
            }
        }
        match take capture emit_ir(verified, checks, paths, sites, sanitize) {
            success(ir) => take ir,
            failure(error) => {
                try report_emit_error(loaded, error)
                return 1
            }
        }
    } else { new() }
    for target in targets {
        let bytes = if let BuildArtifact.NativeIr = target.artifact { native_ir.as_bytes() }
            else { ir.as_bytes() }
        let status = try publish_artifact(target.path.as_path(), bytes, native_ir.as_bytes(), loaded, opt, target.artifact, clang, libraries, sanitize)
        if status != 0 { return status }
    }
    0
}

pub parent fn build_llvm(read loaded: PackageSources, read output: path.Path, checks: OverflowChecks,
    opt: OptLevel, artifact: BuildArtifact, read clang: path.Path, read libraries: List<String> = List<String>(), sanitize: bool = false): i32 throws io.Error {
    var targets = List<BuildOutput>()
    targets.push(BuildOutput(artifact, output.to_path_buf()))
    try build_llvm_targets(loaded, targets.as_slice(), checks, opt, clang, libraries, sanitize)
}
