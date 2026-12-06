import std.{ env, fs, io, path, process, sys }
import std.ffi.{ OsStr, cstring, os_str_from_text }
import std.io.{ BufRead, Reader, Writer }
import std.macros.format
import alloc.vec.{ List, new }
import alloc.hash_map.Map
import alloc.string.{ String, from_text }
import core.clone.Clone
import core.text.Text
import mettle_editor.{ FormatError, LSP_HEADER_BYTES, LspDiagnostic, LspFrame, NamedDocPage, doc_references, extract_docs, format_command_source, frame_lsp_message, lsp_diagnostics, lsp_frame_extent, lsp_session, path_from_uri, render_docs }
import mettle_syntax.{ Kind, Token, tokenize, parse, parse_expanded, node_name }
import mettle_syntax.macros.Origin
import mettle_syntax.reference_kind
import mettle_foundation.{ Phase, Diagnostics, SOURCE_BYTES, Span, invalid_utf8 }
import mettle_packages.{ ClearError, PackageError, PackageGraph, PackagePhase, ResolveOptions, ResolvedPackage, cache_root, clear_store, resolve_with }
import mettle_pipeline.{ CheckError, CheckPhase, CompileError, LibraryRoot, LoweringError, ModuleLink, ModuleVisibility, SourceFile, SourceModule, active_items, check_modules, compile_modules, expand_modules, imported_module_candidates, library_references, module_declarations, prepare_test_functions, refresh_inline_items, shadows_library, source_file }
import mettle_syntax.inspect.{ InspectionError, project, project_recovered }
import mettle_backend_llvm.{ CallerSite, LinkError, OverflowChecks, caller_spans, compile_object, emit_ir, link_executable }

module inspection;
module harness;

extern "C" {
    unsafe fn statx(directory: i32, name: ptr<read u8>, flags: i32, mask: u32, result: ptr<mut u64>): i32;
}

fn phase_name(phase: Phase): read Text from static {
    match phase { Phase.Lex => "lex", Phase.Parse => "parse", Phase.Feature => "feature", Phase.Limit => "limit" }
}

fn report(read diagnostics: Diagnostics): i32 {
    for issue in diagnostics.issues.as_slice() {
        let phase = phase_name(issue.phase)
        let begin = issue.span.begin
        let end = issue.span.end
        let message = issue.message
        io.eprint(f"error[{phase}] {begin}:{end} {message}\n")
    }
    if diagnostics.error_count == 0 { 0 } else { 1 }
}

fn write_printable(mut out: Writer, read bytes: [u8]): Unit throws io.Error {
    var start = 0usize
    while let present(invalid) = invalid_utf8(read bytes[start..]) {
        let end = start + invalid
        try out.write_all(read bytes[start..end])
        try out.write("?")
        start = end + 1usize
    }
    try out.write_all(read bytes[start..])
}

fn line_starts(read bytes: [u8]): List<usize> {
    var starts = new<usize>()
    starts.push(0usize)
    for index in 0usize..bytes.len() {
        if bytes[index] == b'\n' { starts.push(index + 1usize) }
    }
    starts
}

fn write_source_issue(mut out: Writer, read source: path.Path, read bytes: [u8],
    read starts: List<usize>, offset: usize, read phase: Text, read message: Text,
    read level: Text = "error"): Unit throws io.Error {
    let line = starts.as_slice().partition_point(fn(read start: usize): bool { start <= offset })
    let start = starts[line - 1usize]
    let end = if line < starts.len() { starts[line] - 1usize } else { bytes.len() }
    var column = 1usize
    for byte in bytes[start..offset] {
        if (byte & 192u8) != 128u8 { column += 1usize }
    }
    try out.write_path(source)
    if phase.is_empty() { try out.write_line(f":{line}:{column}: note: {message}") }
    else { try out.write_line(f":{line}:{column}: {level}[{phase}]: {message}") }
    try write_printable(mut out, read bytes[start..end])
    try out.write("\n")
    for byte in bytes[start..offset] {
        if (byte & 192u8) != 128u8 {
            try out.write_all([if byte == b'\t' { b'\t' } else { b' ' }])
        }
    }
    try out.write_line("^")
}

type MacroSource {
    bytes: List<u8>
    origins: List<Origin>
}

fn write_mapped_issue(mut out: Writer, read display: path.Path, read original: [u8], read starts: List<usize>,
    read origins: [Origin], at: usize, read phase: Text, read message: Text): Unit throws io.Error {
    if !origins.is_empty() {
        let index = origins.partition_point(fn(read origin: Origin): bool { origin.start <= at })
        let origin = origins[index - 1usize]
        if let present(call) = origin.invocation, origin.spelling.source != call.source {
            try write_source_issue(mut out, display, original, starts, call.begin as usize, phase, message)
            return
        }
        let offset = origin.spelling.begin as usize + if origin.spelling.begin == origin.spelling.end { 0usize } else { at - origin.start }
        try write_source_issue(mut out, display, original, starts, offset, phase, message)
        if let present(call) = origin.invocation {
            if offset < call.begin as usize || offset >= call.end as usize {
                try write_source_issue(mut out, display, original, starts, call.begin as usize, "", "expanded from this macro invocation")
            }
        }
    } else {
        try write_source_issue(mut out, display, original, starts, at, phase, message)
    }
}

fn report_source(read source: path.PathInput, read bytes: [u8], read diagnostics: Diagnostics,
    read origins: [Origin]): i32 throws io.Error {
    if diagnostics.error_count == 0usize { return 0 }
    let canonical = capture fs.canonicalize(source)
    let display = match read canonical {
        success(resolved) => resolved.as_path(),
        failure(_) => source.as_path()
    }
    let starts = line_starts(bytes)
    var out = io.buf_writer(io.stderr())
    for issue in diagnostics.issues.as_slice() {
        try write_mapped_issue(mut out, display, bytes, starts, origins, issue.span.begin as usize,
            phase_name(issue.phase), issue.message)
    }
    try out.flush()
    1
}

fn read_source(mut input: Reader, limit: usize): List<u8>? throws io.Error {
    var bytes = new<u8>()
    var chunk = [0u8; 4096]
    loop {
        let remaining = limit - bytes.len()
        let capacity = if remaining < 4096usize { remaining + 1usize } else { 4096usize }
        let count = try input.read_some(chunk.split_at_mut(capacity).0)
        if count > remaining { return none }
        if count == 0usize { return present(bytes) }
        bytes.extend_from_slice(chunk.split_at(count).0)
    }
}

fn load_source(read source: path.PathInput): List<u8>? throws io.Error {
    var input = try fs.open(source)
    let metadata = try input.metadata()
    if metadata.is_file() && metadata.len() > SOURCE_BYTES as u64 { return none }
    try read_source(mut input, SOURCE_BYTES)
}

fn package_input(read source: path.Path): bool {
    if let present(name) = source.file_name() {
        if name.same(std.ffi.os_str_from_text("package.mettle")) { return true }
    }
    source.is_dir()
}

fn report_read_error(read source: path.Path, read error: io.Error): i32 throws io.Error {
    var out = io.buf_writer(io.stderr())
    let message = error.message()
    try out.write("mettle: error[io]: cannot read ")
    try out.write_path(source)
    try out.write_line(f": {message}")
    try out.flush()
    1
}

fn report_package_error(read error: PackageError): i32 throws io.Error {
    var out = io.buf_writer(io.stderr())
    try out.write_path(error.path)
    let begin = error.begin
    let end = error.end
    let message = error.message.as_text()
    let phase = match error.phase {
        PackagePhase.Manifest => "manifest", PackagePhase.Package => "package",
        PackagePhase.Lock => "lock", PackagePhase.Io => "io", PackagePhase.Feature => "feature"
    }
    try out.write_line(f":{begin}:{end}: error[{phase}]: {message}")
    try out.flush()
    1
}

fn check_phase_name(phase: CheckPhase): read Text from static {
    match phase {
        CheckPhase.Feature => "feature", CheckPhase.Lex => "lex", CheckPhase.Name => "name",
        CheckPhase.Type => "type", CheckPhase.Signature => "signature", CheckPhase.Attribute => "attribute",
        CheckPhase.Macro => "macro", CheckPhase.Effects => "effects",
        CheckPhase.Region => "region",
        CheckPhase.Constant => "constant", CheckPhase.Parse => "parse", CheckPhase.Limit => "limit",
        CheckPhase.Unsafe => "unsafe",
        CheckPhase.Ownership => "ownership"
    }
}

fn report_check_error(read source: path.PathInput, read bytes: [u8], error: CheckError,
    read origins: [Origin], read detail: Text = ""): i32 throws io.Error {
    var out = io.buf_writer(io.stderr())
    let phase = check_phase_name(error.phase)
    let canonical = capture fs.canonicalize(source)
    let display = match read canonical {
        success(resolved) => resolved.as_path(),
        failure(_) => source.as_path()
    }
    let message = if detail.is_empty() { error.message } else { read detail }
    try write_mapped_issue(mut out, display, bytes, line_starts(bytes), origins, error.span.begin as usize, phase, message)
    try out.flush()
    1
}

fn load_module(read source: path.Path, index: usize, package_index: usize, parent: usize?,
    read features: List<String>, debug_assertions: bool): (SourceModule, MacroSource)? throws io.Error {
    if index > 4294967295usize {
        io.eprint("error[limit]: source indices exceed the 32-bit span representation\n")
        return none
    }
    let loaded = match take capture load_source(source) {
        success(content) => take content,
        failure(error) => {
            let _ = try report_read_error(source, error)
            return none
        }
    }
    let present(bytes) = loaded else {
        io.eprint("error[limit] 0:0 source file must be smaller than 4 GiB\n")
        return none
    }
    let parsed = parse(bytes.as_slice(), index as u32)
    let no_origins = List<Origin>()
    if try report_source(source, bytes.as_slice(), parsed.diagnostics, no_origins.as_slice()) != 0 { return none }
    let items = match take capture active_items(bytes.as_slice(), parsed, features, debug_assertions) {
        success(items) => take items,
        failure(error) => {
            let _ = try report_check_error(source, bytes.as_slice(), error, no_origins.as_slice())
            return none
        }
    }
    present((SourceModule(present(SourceFile(take bytes, take parsed, List<(u32, usize)>())),
        index, Map<List<u8>, ModuleLink>(), package_index, parent, take items),
        MacroSource(List<u8>(), List<Origin>())))
}

fn check_source(read source: path.Path, read features: List<String>, read library_dir: path.Path,
    debug_assertions: bool): i32 throws io.Error {
    let present(loaded) = try load_single_graph(source, features, library_dir, debug_assertions) else { return 1 }
    try check_loaded(loaded, true)
}

fn mount_name(read name: Text): List<u8> {
    var bytes = name.as_bytes().to_vec()
    for index in 0usize..bytes.len() {
        if bytes[index] == b'-' { bytes[index] = b'_' }
    }
    bytes
}

fn package_mounts(read graph: PackageGraph, read source_indices: List<usize?>): List<Map<List<u8>, usize>> {
    var mounts = List<Map<List<u8>, usize>>()
    var roots = Map<List<u8>, usize?>()
    for index in 0usize..graph.packages.len() {
        var aliases = Map<List<u8>, usize>()
        let present(source_index) = source_indices[index] else {
            mounts.push(take aliases)
            continue
        }
        let package = read graph.packages[index]
        let name = mount_name(package.name.as_text())
        if package.is_library {
            if roots.contains_key(name) { let _ = roots.insert(take name, none) }
            else { let _ = roots.insert(take name, present(source_index)) }
        }
        let _ = aliases.insert(mount_name(package.name.as_text()), source_index)
        for edge in package.dependencies.as_slice() {
            if !edge.is_host && graph.packages[edge.package].is_library {
                if let present(dependency) = source_indices[edge.package] {
                    let _ = aliases.insert(mount_name(edge.name.as_text()), dependency)
                }
            }
        }
        mounts.push(take aliases)
    }
    for root in roots {
        if let present(index) = root.value {
            if !mounts[0].contains_key(root.key) {
                let _ = mounts[0].insert(root.key.as_slice().to_vec(), index)
            }
        }
    }
    mounts
}

fn regular_source(read source: path.Path): bool throws io.Error {
    match take capture fs.metadata(source) {
        success(info) => info.is_file(),
        failure(error) => match error.kind() {
            io.ErrorKind.NotFound | io.ErrorKind.NotADirectory => false,
            _ => { throw error }
        }
    }
}

type ModulePath {
    source: path.PathBuf
    children: path.PathBuf
    expansion: MacroSource
}

type PackageSources {
    sources: List<SourceModule>
    paths: List<ModulePath>
    mounts: List<Map<List<u8>, usize>>
    libraries: Map<List<u8>, usize>
    executable: bool
    root_assemblies: List<u32>
    root_features: List<String>
}

fn load_graph(read graph: PackageGraph, read library_dir: path.Path, debug_assertions: bool,
    harness_build: bool = false): PackageSources? throws io.Error {
    if !graph.build_scripts.is_empty() || !graph.macros.is_empty() {
        io.eprint("mettle: error[feature]: native compilation does not execute build scripts or procedural macros yet\n")
        return none
    }
    var sources = List<SourceModule>()
    var paths = List<ModulePath>()
    var seen = Map<path.PathBuf, Unit>()
    var source_indices = List<usize?>()
    for package_index in 0usize..graph.packages.len() {
        let package = read graph.packages[package_index]
        if package.is_host || (package_index != 0usize && !package.is_library) {
            source_indices.push(none)
            continue
        }
        let source = match read package.entry {
            present(entry) => entry.as_path(),
            none => {
                io.eprint("mettle: error[internal]: selected target package has no source entry\n")
                return none
            }
        }
        if seen.insert(source.to_path_buf(), ()).is_present() {
            io.eprint("error[name]: source file has more than one module identity\n")
            return none
        }
        let index = sources.len()
        let present((module_source, expansion)) = try load_module(source, index, package_index, none, package.features, debug_assertions) else { return none }
        paths.push(ModulePath(source.to_path_buf(), source.parent().or_panic().to_path_buf(), take expansion))
        sources.push(take module_source)
        source_indices.push(present(index))
    }
    var loaded = PackageSources(take sources, take paths, package_mounts(graph, source_indices),
        Map<List<u8>, usize>(), !graph.packages[0usize].is_library, List<u32>(), List<String>())
    if !try discover_modules(mut loaded, mut seen, graph.packages.as_slice(), List<String>(),
        library_dir, debug_assertions, harness_build) { return none }
    present(take loaded)
}

fn discover_modules(mut loaded: PackageSources, mut seen: Map<path.PathBuf, Unit>,
    read packages: [ResolvedPackage], read standalone_features: List<String>,
    read library_dir: path.Path, debug_assertions: bool, harness_build: bool): bool throws io.Error {
    let first_library = loaded.mounts.len()
    let mount_libraries = !library_dir.as_os_str().is_empty()
    if mount_libraries {
        for _ in 0usize..(LibraryRoot.Std as usize + 1usize) { loaded.mounts.push(Map<List<u8>, usize>()) }
    }
    let no_features = List<String>()
    var owner = 0usize
    while owner < loaded.sources.len() {
        let package_index = loaded.sources[owner].package_index
        let features = if package_index < packages.len() { read packages[package_index].features }
            else if packages.is_empty() && package_index == 0usize { read standalone_features }
            else { read no_features }
        let declarations = match take capture module_declarations(loaded.sources, owner) {
            success(declarations) => take declarations,
            failure(error) => {
                let _ = try report_module_error(loaded, owner, error)
                return false
            }
        }
        for declaration in take declarations {
            if loaded.sources[owner].modules.contains_key(declaration.name) {
                let _ = try report_module_error(loaded, owner,
                    CheckError(CheckPhase.Name, declaration.span, "duplicate module"))
                return false
            }
            let directory = loaded.paths[owner].children.join(path.path_buf_from_bytes(declaration.name.as_slice()))
            let index = loaded.sources.len()
            if let present(body) = declaration.body {
                let file = loaded.sources[owner].file
                let source = source_file(loaded.sources, owner)
                let items = match take capture active_items(source.bytes.as_slice(), source.syntax, features, debug_assertions, present(body)) {
                    success(items) => take items,
                    failure(error) => {
                        let _ = try report_module_error(loaded, owner, error)
                        return false
                    }
                }
                let _ = loaded.sources[owner].modules.insert(take declaration.name, ModuleLink(index, declaration.visibility))
                loaded.paths.push(ModulePath(path.PathBuf.new(), take directory, MacroSource(List<u8>(), List<Origin>())))
                loaded.sources.push(SourceModule(none, file, Map<List<u8>, ModuleLink>(), package_index, present(owner), take items))
                continue
            }
            var filename = declaration.name.as_slice().to_vec()
            filename.extend_from_slice(b".mt")
            let flat = loaded.paths[owner].children.join(path.path_buf_from_bytes(filename.as_slice()))
            let nested = directory.join("module.mt")
            let flat_exists = try regular_source(flat.as_path())
            let nested_exists = try regular_source(nested.as_path())
            if flat_exists == nested_exists {
                let reason = if flat_exists { "external module matches both source paths" }
                    else { "external module source file does not exist" }
                let _ = try report_module_error(loaded, owner,
                    CheckError(CheckPhase.Name, declaration.span, reason))
                return false
            }
            let source = try fs.canonicalize(if flat_exists { flat.as_path() } else { nested.as_path() })
            if seen.insert(source.to_path_buf(), ()).is_present() {
                let _ = try report_module_error(loaded, owner,
                    CheckError(CheckPhase.Name, declaration.span, "source file has more than one module identity"))
                return false
            }
            let present((module_source, expansion)) = try load_module(source.as_path(), index, package_index, present(owner), features, debug_assertions) else { return false }
            let _ = loaded.sources[owner].modules.insert(take declaration.name, ModuleLink(index, declaration.visibility))
            loaded.paths.push(ModulePath(take source, take directory, take expansion))
            loaded.sources.push(take module_source)
        }
        let implicit_candidates = imported_module_candidates(loaded.sources, owner)
        for (target_owner, candidate_name, candidate_span) in take implicit_candidates {
            if loaded.sources[target_owner].modules.contains_key(candidate_name) ||
                loaded.mounts[loaded.sources[target_owner].package_index].contains_key(candidate_name) { continue }
            let directory = loaded.paths[target_owner].children.join(path.path_buf_from_bytes(candidate_name.as_slice()))
            var filename = candidate_name.as_slice().to_vec()
            filename.extend_from_slice(b".mt")
            let flat = loaded.paths[target_owner].children.join(path.path_buf_from_bytes(filename.as_slice()))
            let nested = directory.join("module.mt")
            let flat_exists = try regular_source(flat.as_path())
            let nested_exists = try regular_source(nested.as_path())
            if !flat_exists && !nested_exists { continue }
            if flat_exists && nested_exists {
                let _ = try report_module_error(loaded, target_owner,
                    CheckError(CheckPhase.Name, candidate_span, "external module matches both source paths"))
                return false
            }
            let source = try fs.canonicalize(if flat_exists { flat.as_path() } else { nested.as_path() })
            if seen.insert(source.to_path_buf(), ()).is_present() { continue }
            let index = loaded.sources.len()
            let target_pkg = loaded.sources[target_owner].package_index
            let target_features = if target_pkg < packages.len() { read packages[target_pkg].features }
                else if packages.is_empty() && target_pkg == 0usize { read standalone_features }
                else { read no_features }
            let present((module_source, expansion)) = try load_module(source.as_path(), index, target_pkg, present(target_owner), target_features, debug_assertions) else { return false }
            let _ = loaded.sources[target_owner].modules.insert(take candidate_name, ModuleLink(index, ModuleVisibility.Private))
            loaded.paths.push(ModulePath(take source, take directory, take expansion))
            loaded.sources.push(take module_source)
        }
        if mount_libraries {
            var references = library_references(source_file(loaded.sources, owner), loaded.sources[owner].items)
            if owner == 0usize && harness_build {
                references.push((LibraryRoot.Std, Span(0u32, 0u32, 0u32)))
                references.push((LibraryRoot.Core, Span(0u32, 0u32, 0u32)))
            }
            for (root, span) in references.as_slice() {
                let spelling = root.spelling().as_bytes().to_vec()
                let shadowed = if package_index >= first_library { loaded.sources[owner].modules.contains_key(spelling) }
                    else { shadows_library(loaded.sources, owner, spelling) }
                if shadowed || loaded.mounts[package_index].contains_key(spelling) {
                    continue
                }
                let library_package = first_library + root as usize
                if package_index >= first_library && library_package > package_index {
                    let _ = try report_module_error(loaded, owner,
                        CheckError(CheckPhase.Name, span, "native library dependency must follow core <- alloc <- std"))
                    return false
                }
                if loaded.libraries.contains_key(spelling) { continue }
                let directory = library_dir.join(root.spelling())
                let entry = directory.join("module.mt")
                if !try regular_source(entry.as_path()) {
                    let _ = try report_module_error(loaded, owner,
                        CheckError(CheckPhase.Name, span, "native library root requires NAME/module.mt in --library-dir"))
                    return false
                }
                let canonical = try fs.canonicalize(entry.as_path())
                if seen.insert(canonical.to_path_buf(), ()).is_present() {
                    let _ = try report_module_error(loaded, owner,
                        CheckError(CheckPhase.Name, span, "source file has more than one module identity"))
                    return false
                }
                let index = loaded.sources.len()
                let present((module_source, expansion)) = try load_module(canonical.as_path(), index, library_package, none, no_features, debug_assertions) else { return false }
                let _ = loaded.libraries.insert(take spelling, index)
                loaded.paths.push(ModulePath(take canonical, take directory, take expansion))
                loaded.sources.push(take module_source)
            }
        }
        owner += 1usize
    }
    try expand_loaded(mut loaded, packages, standalone_features, debug_assertions, harness_build)
}

fn expand_loaded(mut loaded: PackageSources, read packages: [ResolvedPackage],
    read standalone_features: List<String>, debug_assertions: bool, harness_build: bool): bool throws io.Error {
    var feature_sets = List<List<String>>()
    if packages.is_empty() {
        feature_sets.push(standalone_features.clone())
    } else {
        for package in packages { feature_sets.push(package.features.clone()) }
    }
    if harness_build { loaded.root_features = feature_sets[0usize].clone() }
    var detail = from_text("")
    let expansions = match take capture expand_modules(loaded.sources, loaded.mounts, loaded.libraries,
        feature_sets, debug_assertions, mut detail) {
        success(result) => take result,
        failure(error) => {
            let _ = try report_module_error(loaded, error.span.source as usize, error, detail.as_text())
            return false
        }
    }
    let no_features = List<String>()
    var index = 0usize
    for candidate in take expansions {
        let current = index
        index += 1usize
        let present((expansion, references)) = take candidate else { continue }
        let package_index = loaded.sources[current].package_index
        let features = if package_index < feature_sets.len() { read feature_sets[package_index] } else { read no_features }
        let syntax = parse_expanded(expansion.bytes.as_slice(), current as u32, expansion.assemblies.as_slice())
        if syntax.diagnostics.error_count != 0usize {
            let original = source_file(loaded.sources, current).bytes.as_slice()
            let source = loaded.paths[current].source.as_path()
            let _ = try report_source(source, original, syntax.diagnostics, expansion.origins.as_slice())
            return false
        }
        let items = match take capture active_items(expansion.bytes.as_slice(), syntax, features, debug_assertions) {
            success(items) => take items,
            failure(error) => {
                let original = source_file(loaded.sources, current).bytes.as_slice()
                let source = loaded.paths[current].source.as_path()
                let _ = try report_check_error(source, original, error, expansion.origins.as_slice())
                return false
            }
        }
        let previous_bytes = {
            let current_source = mut loaded.sources[current]
            current_source.items = take items
            let previous = core.mem.replace(mut current_source.content,
                present(SourceFile(take expansion.bytes, take syntax, take references))).or_panic()
            take previous.bytes
        }
        loaded.paths[current].expansion = MacroSource(take previous_bytes, take expansion.origins)
        if current == 0usize && harness_build { loaded.root_assemblies = take expansion.assemblies }
        if let failure(error) = capture refresh_inline_items(mut loaded.sources, current, features, debug_assertions) {
            let _ = try report_module_error(loaded, current, error)
            return false
        }
    }
    true
}

fn load_single_graph(read source: path.Path, read features: List<String>, read library_dir: path.Path,
    debug_assertions: bool, harness_build: bool = false): PackageSources? throws io.Error {
    let present((module_source, expansion)) = try load_module(source, 0, 0, none, features, debug_assertions) else { return none }
    let canonical = try fs.canonicalize(source)
    try load_standalone_modules(take canonical, take module_source, take expansion, features, library_dir,
        debug_assertions, harness_build)
}

fn load_standalone_modules(take canonical: path.PathBuf, take module_source: SourceModule, take expansion: MacroSource,
    read features: List<String>, read library_dir: path.Path, debug_assertions: bool,
    harness_build: bool = false): PackageSources? throws io.Error {
    var sources = List<SourceModule>()
    sources.push(take module_source)
    var paths = List<ModulePath>()
    let children = canonical.parent().or_panic().to_path_buf()
    var seen = Map<path.PathBuf, Unit>()
    let _ = seen.insert(canonical.to_path_buf(), ())
    paths.push(ModulePath(take canonical, take children, take expansion))
    var mounts = List<Map<List<u8>, usize>>()
    mounts.push(Map<List<u8>, usize>())
    var loaded = PackageSources(take sources, take paths, take mounts, Map<List<u8>, usize>(), true,
        List<u32>(), List<String>())
    if !try discover_modules(mut loaded, mut seen, List<ResolvedPackage>().as_slice(), features, library_dir,
        debug_assertions, harness_build) { return none }
    present(take loaded)
}

fn report_module_error(read loaded: PackageSources, index: usize, error: CheckError, read detail: Text = ""): i32 throws io.Error {
    let file = loaded.sources[index].file
    let path = read loaded.paths[file]
    let origins = path.expansion.origins.as_slice()
    let original = if origins.is_empty() { source_file(loaded.sources, file).bytes.as_slice() } else { path.expansion.bytes.as_slice() }
    try report_check_error(path.source.as_path(), original, error, origins, detail)
}

fn check_loaded(read loaded: PackageSources, executable: bool): i32 throws io.Error {
    match take capture check_modules(loaded.sources, loaded.mounts, executable, loaded.libraries) {
        failure(error) => try report_compile_error(loaded, error),
        success(_) => 0
    }
}

fn report_compile_error(read loaded: PackageSources, error: CompileError): i32 throws io.Error {
    match error {
        CompileError.Check(error) => try report_module_error(loaded, error.span.source as usize, error),
        CompileError.Lower(LoweringError.Unsupported(span)) => try report_module_error(loaded, span.source as usize,
            CheckError(CheckPhase.Feature, span, "native lowering does not support this construct yet")),
        CompileError.Lower(err) => {
            if env.var_os(os_str_from_text("METTLE_AUDIT")).is_present() {
                match err {
                    LoweringError.Inconsistent(span) => {
                        let _ = try report_module_error(loaded, span.source as usize, CheckError(CheckPhase.Feature, span, "lowering: Inconsistent"))
                    },
                    LoweringError.Invalid(inv) => {
                        let code = inv.violation as u32
                        io.eprint(f"[AUDIT:lower-invalid] violation={code}\n")
                        let _ = try report_module_error(loaded, inv.span.source as usize, CheckError(CheckPhase.Feature, inv.span, "lowering: InvalidIr"))
                    },
                    LoweringError.Uninitialized(span) => {
                        let _ = try report_module_error(loaded, span.source as usize, CheckError(CheckPhase.Feature, span, "lowering: Uninitialized"))
                    },
                    LoweringError.Unsupported(span) => {
                        let _ = try report_module_error(loaded, span.source as usize, CheckError(CheckPhase.Feature, span, "lowering: Unsupported"))
                    }
                }
            }
            io.eprint("mettle: error[internal]: lowering did not produce valid IR\n")
            1
        }
    }
}

fn check_graph(read graph: PackageGraph, read library_dir: path.Path, debug_assertions: bool): i32 throws io.Error {
    let present(loaded) = try load_graph(graph, library_dir, debug_assertions) else { return 1 }
    try check_loaded(loaded, !graph.packages[0].is_library)
}

fn check_input(read source: path.Path, read entry: Text, read options: ResolveOptions, package_options: bool,
    read library_dir: path.Path, debug_assertions: bool): i32 throws io.Error {
    if !package_input(source) {
        if package_options {
            io.eprint("mettle: error[package]: --entry, --no-default-features, --registry, --locked, --offline and --frozen need a package directory or package.mettle\n")
            return 2
        }
        return try check_source(source, options.features, library_dir, debug_assertions)
    }
    if source.is_dir() { return try check_package(source, entry, options, library_dir, debug_assertions) }
    if let present(parent) = source.parent() {
        if !parent.as_os_str().is_empty() { return try check_package(parent, entry, options, library_dir, debug_assertions) }
    }
    try check_package(path.path_from_text("."), entry, options, library_dir, debug_assertions)
}

fn check_package(read directory: path.Path, read entry: Text, read options: ResolveOptions,
    read library_dir: path.Path, debug_assertions: bool): i32 throws io.Error {
    match take capture resolve_with(directory, entry, options) {
        success(graph) => { try check_graph(graph, library_dir, debug_assertions) },
        failure(error) => { try report_package_error(error) }
    }
}

fn check_usage(): i32 {
    io.eprint("usage: mettle-selfhost check INPUT [--standalone] [--target TRIPLE] [--profile debug|release] [--library-dir PATH] [--entry NAME] [--features a,b] [--no-default-features] [--registry PATH] [--cache-dir PATH] [--locked|--offline|--frozen]\n")
    2
}

fn supported_target(read value: OsStr): bool {
    if value.same(os_str_from_text("x86_64-unknown-linux-gnu")) { return true }
    io.eprint("mettle: error[feature]: native compilation supports only the hosted x86_64-unknown-linux-gnu target\n")
    false
}

copy enum PackageOption { Accepted, Invalid, Other }

type PackageFlags {
    entry: usize?
    options: ResolveOptions
    package_only: bool
}

extend PackageFlags {
    mut fn parse(read args: env.ArgsOs, mut index: usize): PackageOption {
        let option = args[index].as_os_str()
        if option.same(os_str_from_text("--entry")) {
            index += 1usize
            if index == args.len() || self.entry.is_present() { return PackageOption.Invalid }
            let present(entry) = args[index].as_os_str().to_str() else { return PackageOption.Invalid }
            if entry.is_empty() || entry.as_bytes()[0usize] == b'-' { return PackageOption.Invalid }
            self.entry = present(index)
        } else if option.same(os_str_from_text("--features")) {
            index += 1usize
            if index == args.len() { return PackageOption.Invalid }
            let present(value) = args[index].as_os_str().to_str() else { return PackageOption.Invalid }
            if !value.is_empty() && value.as_bytes()[0usize] == b'-' { return PackageOption.Invalid }
            for feature in value.split(",") {
                if !feature.is_empty() { self.options.features.push(from_text(feature)) }
            }
            return PackageOption.Accepted
        } else if option.same(os_str_from_text("--no-default-features")) {
            self.options.default_features = false
        } else if option.same(os_str_from_text("--registry")) {
            index += 1usize
            if index == args.len() { return PackageOption.Invalid }
            let registry = args[index].as_os_str()
            let bytes = registry.as_bytes()
            if bytes.is_empty() || bytes[0usize] == b'-' { return PackageOption.Invalid }
            self.options.registries.push(path.path_from_os_str(registry).to_path_buf())
        } else if option.same(os_str_from_text("--cache-dir")) {
            index += 1usize
            if index == args.len() || self.options.cache_dir.is_present() { return PackageOption.Invalid }
            let directory = args[index].as_os_str()
            let bytes = directory.as_bytes()
            if bytes.is_empty() || bytes[0usize] == b'-' { return PackageOption.Invalid }
            self.options.cache_dir = present(path.path_from_os_str(directory).to_path_buf())
            return PackageOption.Accepted
        } else if option.same(os_str_from_text("--locked")) {
            self.options.locked = true
        } else if option.same(os_str_from_text("--offline")) {
            self.options.offline = true
        } else if option.same(os_str_from_text("--frozen")) {
            self.options.locked = true
            self.options.offline = true
        } else if option.same(os_str_from_text("--standalone")) {
            return PackageOption.Accepted
        } else {
            return PackageOption.Other
        }
        self.package_only = true
        PackageOption.Accepted
    }
}

fn run_check(read args: env.ArgsOs): i32 throws io.Error {
    var position = 2usize
    var input: usize? = none
    var libraries: usize? = none
    var debug: bool? = none
    var target_selected = false
    var package = PackageFlags(none, ResolveOptions(), false)
    while position < args.len() {
        let arg = args[position].as_os_str()
        if arg.same(os_str_from_text("--library-dir")) {
            position += 1usize
            if position == args.len() || libraries.is_present() { return check_usage() }
            let bytes = args[position].as_os_str().as_bytes()
            if !bytes.is_empty() && bytes[0usize] == b'-' { return check_usage() }
            libraries = present(position)
        } else if arg.same(os_str_from_text("--target")) {
            position += 1usize
            if position == args.len() || target_selected { return check_usage() }
            if !supported_target(args[position].as_os_str()) { return 1 }
            target_selected = true
        } else if arg.same(os_str_from_text("--profile")) {
            position += 1usize
            if position == args.len() || debug.is_present() { return check_usage() }
            let profile = args[position].as_os_str()
            if profile.same(os_str_from_text("debug")) { debug = present(true) }
            else if profile.same(os_str_from_text("release")) { debug = present(false) }
            else { return check_usage() }
        } else {
            match package.parse(args, mut position) {
                PackageOption.Invalid => { return check_usage() },
                PackageOption.Accepted => {},
                PackageOption.Other => {
                    let bytes = arg.as_bytes()
                    if (!bytes.is_empty() && bytes[0usize] == b'-') || input.is_present() { return check_usage() }
                    input = present(position)
                }
            }
        }
        position += 1usize
    }
    let present(index) = input else { return check_usage() }
    let source = path.path_from_os_str(args[index].as_os_str())
    let library_dir = if let present(index) = libraries { path.path_from_os_str(args[index].as_os_str()) }
        else { path.path_from_text("") }
    let entry = if let present(selected) = package.entry { args[selected].as_os_str().to_str().or_panic() } else { "main" }
    try check_input(source, entry, package.options, package.package_only, library_dir, debug.or(true))
}

copy enum BuildArtifact { Llvm, Object, Executable }

fn find_clang(read clang: path.Path): path.PathBuf throws io.Error {
    let parent = clang.parent()
    if let present(directory) = parent {
        if !directory.as_os_str().is_empty() { return clang.to_path_buf() }
    }
    if let present(search) = take env.var_os(os_str_from_text("PATH")) {
        for directory in env.split_paths(search.as_os_str()) {
            let candidate = directory.join(clang)
            if try regular_source(candidate.as_path()) { return candidate }
        }
    }
    throw io.from_kind(io.ErrorKind.NotFound)
}

fn report_tool_error(take error: LinkError, artifact: BuildArtifact): Unit {
    let object = if let BuildArtifact.Object = artifact { true } else { false }
    let phase = if object { "backend" } else { "link" }
    let output = if object { "emit native object" } else { "link native executable" }
    let tool = if object { "object compiler" } else { "linker" }
    match take error {
        LinkError.UnsupportedHost => io.eprint(f"mettle: error[feature]: cannot {output} outside a Linux x86-64 host\n"),
        LinkError.Io(error) => {
            let reason = error.message()
            io.eprint(f"mettle: error[{phase}]: cannot {output}: {reason}\n")
        },
        LinkError.Failed(status) => {
            io.eprint(f"mettle: error[{phase}]: native {tool} failed: {status}\n")
        }
    }
}

fn runtime_archive(): path.PathBuf throws io.Error {
    if let present(configured) = take env.var_os(os_str_from_text("METTLE_RUNTIME")) {
        return path.path_from_os_str(configured.as_os_str()).to_path_buf()
    }
    let executable = try env.current_exe()
    executable.parent().or_panic().join("libmettle_runtime.a")
}

fn stage_artifact(read temporary: path.Path, read output: path.Path, read bytes: [u8],
    artifact: BuildArtifact, read clang: path.Path): bool throws io.Error {
    let ir = temporary.join("module.ll")
    {
        var handle = try fs.create_new(ir)
        try handle.write_all(bytes)
        try handle.sync_all()
    }
    var verifier = process.command_text("llvm-as")
    verifier.arg_text("--disable-output")
    verifier.arg(ir.as_os_str())
    if !(try verifier.status()).succeeded() {
        io.eprint("mettle: error[backend]: LLVM rejected the generated module\n")
        return false
    }
    if let BuildArtifact.Llvm = artifact {
        try fs.rename(ir, output)
        return true
    }
    let program = temporary.join("artifact")
    let tool = match take capture find_clang(clang) {
        success(tool) => take tool,
        failure(error) => {
            report_tool_error(LinkError.Io(take error), artifact)
            return false
        }
    }
    let built = if let BuildArtifact.Object = artifact {
        capture compile_object(tool.as_path(), ir.as_path(), program.as_path())
    } else {
        let runtime = try runtime_archive()
        capture link_executable(tool.as_path(), ir.as_path(), program.as_path(), runtime.as_path())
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

fn create_work_directory(read directory: path.Path, read reserved: OsStr): path.PathBuf throws io.Error {
    let pid = process.id()
    var nonce = 0u64
    var builder = fs.dir_builder()
    builder.mode(448u32)
    loop {
        let name = format(f".mettle-llvm-{pid}-{nonce}.tmp")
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

fn remove_work_directory(read directory: path.Path): Unit {
    match take capture fs.remove_dir_all(directory) {
        success(_) => {},
        failure(error) => {
            let reason = error.message()
            io.eprint(f"mettle: warning[io]: cannot remove temporary directory: {reason}\n")
        }
    }
}

fn publish_artifact(read output: path.Path, read bytes: [u8], artifact: BuildArtifact,
    read clang: path.Path): i32 throws io.Error {
    let present(filename) = output.file_name() else {
        io.eprint("mettle: error[io]: build output must be a file path\n")
        return 1
    }
    let parent = output.parent().or_panic()
    let directory = if parent.as_os_str().is_empty() { path.path_from_text(".") } else { parent }
    let temporary = try create_work_directory(directory, filename)
    let result = capture stage_artifact(temporary.as_path(), output, bytes, artifact, clang)
    remove_work_directory(temporary.as_path())
    match take result {
        failure(error) => {
            let reason = error.message()
            io.eprint(f"mettle: error[io]: cannot verify or publish build output: {reason}\n")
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

fn resolve_caller_sites(read loaded: PackageSources, read spans: List<Span>): (List<List<u8>>, List<CallerSite>)? {
    var paths = List<List<u8>>()
    var positions = List<DebugPositions>()
    var sites = List<CallerSite>()
    if spans.is_empty() { return present((take paths, take sites)) }
    for _ in 0usize..loaded.paths.len() {
        paths.push(List<u8>())
        positions.push(DebugPositions(List<usize>(), List<usize>()))
    }
    for span in spans.as_slice() {
        let source = span.source as usize
        if source >= loaded.paths.len() { return none }
        let module_path = read loaded.paths[source]
        let origins = module_path.expansion.origins.as_slice()
        var offset = span.begin as usize
        if !origins.is_empty() {
            let index = origins.partition_point(fn(read origin: Origin): bool { origin.start <= offset })
            if index == 0usize { return none }
            let origin = origins[index - 1usize]
            if let present(invocation) = origin.invocation {
                if invocation.source != span.source { return none }
                offset = invocation.begin as usize
            } else {
                if origin.spelling.source != span.source { return none }
                offset = origin.spelling.begin as usize + if origin.spelling.begin == origin.spelling.end {
                    0usize
                } else { offset - origin.start }
            }
        }
        let bytes = if origins.is_empty() { source_file(loaded.sources, source).bytes.as_slice() } else { module_path.expansion.bytes.as_slice() }
        if offset > bytes.len() { return none }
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
    present((take paths, take sites))
}

fn build_llvm(read loaded: PackageSources, read output: path.Path, checks: OverflowChecks,
    artifact: BuildArtifact, read clang: path.Path): i32 throws io.Error {
    if !loaded.executable, let BuildArtifact.Executable = artifact {
        io.eprint("mettle: error[feature]: a native library build requires --emit object or --emit llvm\n")
        return 1
    }
    let verified = match take capture compile_modules(loaded.sources, loaded.mounts, loaded.executable, loaded.libraries) {
        success(verified) => take verified,
        failure(error) => { return try report_compile_error(loaded, error) }
    }
    let spans = caller_spans(verified)
    let present((paths, sites)) = take resolve_caller_sites(loaded, spans) else {
        io.eprint("mettle: error[internal]: cannot resolve a caller location in the original source\n")
        return 1
    }
    let ir = match take capture emit_ir(verified, checks, paths, sites) {
        success(ir) => take ir,
        failure(_) => {
            io.eprint("mettle: error[backend]: cannot emit the verified program as hosted LLVM IR\n")
            return 1
        }
    }
    try publish_artifact(output, ir.as_bytes(), artifact, clang)
}

fn load_build_input(read source: path.Path, read entry: Text, read options: ResolveOptions, read library_dir: path.Path,
    debug_assertions: bool, harness_build: bool = false): PackageSources? throws io.Error {
    if package_input(source) {
        let directory = if source.is_dir() { source.to_path_buf() }
            else if let present(parent) = source.parent() {
                if parent.as_os_str().is_empty() { path.path_buf_from_text(".") } else { parent.to_path_buf() }
            } else { path.path_buf_from_text(".") }
        let graph = match take capture resolve_with(directory.as_path(), entry, options) {
            success(graph) => take graph,
            failure(error) => { let _ = try report_package_error(error); return none }
        }
        return try load_graph(graph, library_dir, debug_assertions, harness_build)
    }
    try load_single_graph(source, options.features, library_dir, debug_assertions, harness_build)
}

fn invalid_arguments(): i32 {
    io.eprint("mettle: invalid arguments; use --help\n")
    2
}

copy enum BuildCommand { Build, Run, Bench }

fn build_usage(command: BuildCommand): i32 {
    if let BuildCommand.Run = command { return invalid_arguments() }
    if let BuildCommand.Bench = command {
        io.eprint("usage: mettle-selfhost bench INPUT [FILTER...] [--exact] [--include-ignored|--ignored] [--format human|json] [build options]\n")
        return 2
    }
    io.eprint("usage: mettle-selfhost build INPUT -o OUTPUT [--standalone] [--target TRIPLE] [--library-dir PATH] [--emit executable|object|llvm] [--cc CXX] [--profile debug|release] [--overflow-checks on|off] [--entry NAME] [--features a,b] [--no-default-features] [--registry PATH] [--cache-dir PATH] [--locked|--offline|--frozen]\n")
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

fn create_command_directory(): path.PathBuf? {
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

fn build_and_run(read loaded: PackageSources, checks: OverflowChecks, read clang: path.Path,
    read args: env.ArgsOs, first: usize): i32 throws io.Error {
    let present(temporary) = take create_command_directory() else { return 1 }
    let program = temporary.join("mettle-program")
    let result = capture {
        let code = try build_llvm(loaded, program.as_path(), checks, BuildArtifact.Executable, clang)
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

fn build_and_bench(take sources: PackageSources, checks: OverflowChecks, read clang: path.Path,
    debug_assertions: bool, read options: harness.BenchOptions): i32 throws io.Error {
    var loaded = take sources
    let present(entries) = take try prepare_benchmarks(mut loaded, debug_assertions) else { return 1 }
    let present(temporary) = take create_command_directory() else { return 1 }
    let program = temporary.join("mettle-program")
    let result = capture {
        let code = try build_llvm(loaded, program.as_path(), checks, BuildArtifact.Executable, clang)
        if code == 0 { try harness.run_benchmarks(entries, options, program.as_path(), temporary.as_path()) }
        else { code }
    }
    remove_work_directory(temporary.as_path())
    match take result {
        success(code) => code,
        failure(error) => { throw error }
    }
}

fn run_build(read args: env.ArgsOs, command: BuildCommand): i32 throws io.Error {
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
    var bench_options = harness.BenchOptions(List<List<u8>>(), false, false, false, false)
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
            var nonzero = false
            for digit in bytes {
                if digit < b'0' || digit > b'9' { return build_usage(command) }
                nonzero = nonzero || digit != b'0'
            }
            if !nonzero { return build_usage(command) }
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
            else {
                io.eprint("mettle: error[feature]: native build currently supports only executable, object and LLVM IR output\n")
                return 1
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
    let present(loaded) = take try load_build_input(source, entry, package.options, library_dir, debug_assertions, bench) else { return 1 }
    let checked = if let present(value) = override_checks { value } else { debug_assertions }
    let checks = if checked { OverflowChecks.On } else { OverflowChecks.Off }
    let clang = if let present(tool) = cc { path.path_from_os_str(args[tool].as_os_str()) }
        else { path.path_from_text("clang++") }
    if execute { return try build_and_run(loaded, checks, clang, args, first) }
    if bench { return try build_and_bench(take loaded, checks, clang, debug_assertions, bench_options) }
    let output_index = output.or_panic()
    try build_llvm(loaded, path.path_from_os_str(args[output_index].as_os_str()), checks,
        emit.or(BuildArtifact.Executable), clang)
}

fn report_path_io(read source: path.Path, read action: Text, read reason: Text): Unit throws io.Error {
    var out = io.buf_writer(io.stderr())
    try out.write(f"mettle: error[io]: cannot {action} ")
    try out.write_path(source)
    if !reason.is_empty() { try out.write(f": {reason}") }
    try out.write("\n")
    try out.flush()
}

fn write_format_diff(read source: path.Path, read before: [u8], read after: [u8]): Unit throws io.Error {
    var at = 0usize
    var start = 0usize
    var line = 1usize
    while at < before.len() && at < after.len() && before[at] == after[at] {
        at += 1usize
        if before[at - 1usize] == b'\n' {
            line += 1usize
            start = at
        }
    }
    var end_before = at
    while end_before < before.len() && before[end_before] != b'\n' { end_before += 1usize }
    var end_after = at
    while end_after < after.len() && after[end_after] != b'\n' { end_after += 1usize }
    var out = io.buf_writer(io.stdout())
    try out.write_path(source)
    try out.write(f": would be reformatted (first difference at line {line})\n- ")
    if start == before.len() { try out.write("<end of file>") }
    else { try out.write_all(read before[start..end_before]) }
    try out.write("\n+ ")
    if start == after.len() { try out.write("<end of file>") }
    else { try out.write_all(read after[start..end_after]) }
    try out.write("\n")
    try out.flush()
}

fn format_file(read source: path.Path, check: bool): i32 throws io.Error {
    let bytes = match take capture load_source(source) {
        success(present(bytes)) => take bytes,
        success(none) => {
            io.eprint("mettle: error[limit]: source exceeds the source byte limit\n")
            return 1
        },
        failure(_) => {
            try report_path_io(source, "read", "")
            return 1
        }
    }
    let formatted = match take capture format_command_source(bytes.as_slice(), 0u32) {
        success(formatted) => take formatted,
        failure(FormatError.InvalidSource(diagnostics)) => {
            return try report_source(source, bytes.as_slice(), diagnostics, List<Origin>().as_slice())
        },
        failure(error) => {
            let reason = match read error {
                FormatError.ChangedTokens => "formatting would change the token stream",
                FormatError.ChangedSyntax => "formatting would change the syntax tree",
                FormatError.NotIdempotent => "formatting would not be idempotent",
                FormatError.InvalidSource(_) => "invalid source"
            }
            io.eprint(f"mettle: error[format]: {reason}\n")
            return 1
        }
    }
    if bytes == formatted { return 0 }
    if check {
        try write_format_diff(source, bytes.as_slice(), formatted.as_slice())
        return 1
    }
    let present(parent) = source.parent() else {
        try report_path_io(source, "stage", "")
        return 1
    }
    let directory = if parent.as_os_str().is_empty() { path.path_from_text(".") } else { parent }
    let temporary = match take capture create_work_directory(directory, source.file_name().or_panic()) {
        success(temporary) => take temporary,
        failure(_) => {
            try report_path_io(source, "stage", "")
            return 1
        }
    }
    let staged = temporary.join("formatted")
    let prepared = capture {
        let permissions = (try fs.metadata(source)).permissions().mode() & 4095u32
        try fs.write(staged, formatted.as_slice())
        fs.set_permissions(staged, fs.permissions_from_mode(permissions))
    }
    if let failure(_) = take prepared {
        remove_work_directory(temporary.as_path())
        try report_path_io(source, "write", "")
        return 1
    }
    let replaced = capture fs.rename(staged, source)
    remove_work_directory(temporary.as_path())
    if let failure(error) = take replaced {
        let reason = error.message()
        try report_path_io(source, "replace", reason.as_text())
        return 1
    }
    var out = io.buf_writer(io.stdout())
    try out.write("mettle: formatted ")
    try out.write_path(source)
    try out.write("\n")
    try out.flush()
    0
}

fn run_fmt(read args: env.ArgsOs): i32 throws io.Error {
    var check = false
    var sources = List<usize>()
    for index in 2usize..args.len() {
        let option = args[index].as_os_str()
        if option.same(os_str_from_text("--check")) { check = true }
        else if !option.is_empty() && option.as_bytes()[0usize] != b'-' { sources.push(index) }
        else { return invalid_arguments() }
    }
    if sources.is_empty() { return invalid_arguments() }
    var status = 0i32
    for index in sources.as_slice() {
        if try format_file(path.path_from_os_str(args[index].as_os_str()), check) != 0 { status = 1 }
    }
    status
}

fn gather_doc_files(read source: path.Path, mut files: List<path.PathBuf>): Unit throws io.Error {
    let metadata = try fs.metadata(source)
    if metadata.is_file() {
        files.push(source.to_path_buf())
        return
    }
    if !metadata.is_dir() { throw io.from_kind(io.ErrorKind.InvalidInput) }
    var pending = List<path.PathBuf>()
    pending.push(source.to_path_buf())
    while let present(directory) = take pending.pop() {
        var entries = try fs.read_dir(directory)
        while let present(entry) = take try entries.next_entry() {
            let filename = entry.file_name()
            let name = filename.as_os_str()
            let input = entry.path()
            let kind = try entry.file_type()
            if kind.is_dir() {
                if !name.same(os_str_from_text("target")) && name.as_bytes()[0usize] != b'.' {
                    pending.push(take input)
                }
            } else if let present(extension) = input.extension(), extension.same(os_str_from_text("mt")) {
                if kind.is_file() || (kind.is_symlink() && (try fs.metadata(input)).is_file()) {
                    files.push(take input)
                }
            }
        }
    }
}

fn doc_page_name(read input: path.Path): List<u8> {
    let present(stem) = input.file_stem() else { return input.as_bytes().to_vec() }
    let name = stem.as_bytes()
    let present(parent) = input.parent() else { return name.to_vec() }
    var result = List<u8>()
    for component in parent.iter() {
        if !result.is_empty() { result.push(b'.') }
        result.extend_from_slice(component.as_bytes())
    }
    if !result.is_empty() && stem.same(os_str_from_text("module")) { return result }
    if !result.is_empty() { result.push(b'.') }
    result.extend_from_slice(name)
    result
}

fn package_doc_name(read loaded: PackageSources, read graph: PackageGraph, owner: usize): List<u8> throws io.Error {
    let package = loaded.sources[owner].package_index
    var root = owner
    while let present(parent) = loaded.sources[root].parent { root = parent }
    let base = loaded.paths[root].children.as_path()
    if owner == root && package == 0usize {
        return doc_page_name(path.path_from_os_str(loaded.paths[owner].source.file_name().or_panic()))
    }
    var name = if package == 0usize { List<u8>() }
        else if package < graph.packages.len() { mount_name(graph.packages[package].name.as_text()) }
        else { base.file_name().or_panic().as_bytes().to_vec() }
    let success(relative) = capture loaded.paths[owner].children.as_path().strip_prefix(base) else {
        throw io.from_kind(io.ErrorKind.InvalidData)
    }
    for component in relative.iter() {
        if !name.is_empty() { name.push(b'.') }
        name.extend_from_slice(component.as_bytes())
    }
    take name
}

fn document_file(read source: path.Path, read name: [u8], private_items: bool, standalone: bool,
    mut pages: List<NamedDocPage>): bool throws io.Error {
    let content = match take capture load_source(source) {
        success(content) => take content,
        failure(error) => {
            let _ = try report_read_error(source, error)
            return false
        }
    }
    let present(bytes) = take content else {
        io.eprint("mettle: error[limit]: source file must be smaller than 4 GiB\n")
        return false
    }
    let source_id = pages.len() as u32
    let page = match take capture extract_docs(bytes.as_slice(), source_id, private_items) {
        success(page) => take page,
        failure(diagnostics) => {
            let _ = try report_source(source, bytes.as_slice(), diagnostics, List<Origin>().as_slice())
            return false
        }
    }
    if standalone {
        let references = doc_references(page)
        if !references.is_empty() {
            let starts = line_starts(bytes.as_slice())
            var out = io.buf_writer(io.stderr())
            for reference in references.as_slice() {
                let spelling = core.text.from_utf8(reference.spelling.as_slice()).or_panic()
                let message = format(f"cannot resolve documentation reference '{spelling}' without a package name graph")
                try write_source_issue(mut out, source, bytes.as_slice(), starts, reference.span.begin as usize,
                    "doc-link", message.as_text(), "warning")
            }
            try out.flush()
        }
    }
    pages.push(NamedDocPage(name.to_vec(), source.as_bytes().to_vec(), take page))
    true
}

fn publish_docs(read directory: path.Path, read pages: List<NamedDocPage>): i32 throws io.Error {
    let absolute = if directory.is_absolute() { directory.to_path_buf() }
        else { (try env.current_dir()).join(directory) }
    var output = path.PathBuf.new()
    for component in absolute.iter() {
        if component.same(os_str_from_text("..")) { let _ = output.pop() }
        else if !component.same(os_str_from_text(".")) { output.push(path.path_from_os_str(component)) }
    }
    var prefix = path.PathBuf.new()
    for component in output.iter() {
        prefix.push(path.path_from_os_str(component))
        match take capture fs.symlink_metadata(prefix) {
            success(metadata) => {
                if metadata.is_symlink() {
                    var out = io.buf_writer(io.stderr())
                    try out.write("mettle: error[io]: documentation output contains a symlink: ")
                    try out.write_path(prefix)
                    try out.write("\n")
                    try out.flush()
                    return 1
                }
            },
            failure(error) => {
                if !error.kind().is(io.ErrorKind.NotFound) { throw error }
            }
        }
    }
    if let failure(error) = take capture fs.create_dir_all(output) {
        let reason = error.message()
        try report_path_io(output.as_path(), "create", reason.as_text())
        return 1
    }
    let temporary = try create_work_directory(output.as_path(), os_str_from_text(""))
    let file = temporary.join("page")
    let rendered = render_docs(pages)
    for page in rendered.as_slice() {
        let name = path.path_buf_from_bytes(page.name.as_slice())
        let path = output.join(name)
        let result = capture {
            var options = fs.open_options()
            options.write(true)
            options.create_new(true)
            options.set_mode(384u32)
            {
                var descriptor = try options.open(file)
                try descriptor.write_all(page.bytes.as_slice())
            }
            fs.rename(file, path)
        }
        if let failure(_) = take result {
            remove_work_directory(temporary.as_path())
            try report_path_io(path.as_path(), "write", "")
            return 1
        }
    }
    remove_work_directory(temporary.as_path())
    let count = pages.len()
    let units = if count == 1 { "module" } else { "modules" }
    var out = io.buf_writer(io.stdout())
    try out.write(f"mettle: documented {count} {units} into ")
    try out.write_path(output.join("index.html"))
    try out.write("\n")
    try out.flush()
    0
}

fn run_doc(read args: env.ArgsOs): i32 throws io.Error {
    var output: usize? = none
    var libraries: usize? = none
    var private_items = false
    var inputs = List<path.PathBuf>()
    var package = PackageFlags(none, ResolveOptions(), false)
    var index = 2usize
    while index < args.len() {
        let option = args[index].as_os_str()
        if option.same(os_str_from_text("--private")) { private_items = true }
        else if option.same(os_str_from_text("-o")) {
            index += 1usize
            if index == args.len() { return invalid_arguments() }
            output = present(index)
        } else if option.same(os_str_from_text("--library-dir")) {
            index += 1usize
            if index == args.len() { return invalid_arguments() }
            libraries = present(index)
        } else if option.same(os_str_from_text("--target")) {
            index += 1usize
            if index == args.len() { return invalid_arguments() }
            if !supported_target(args[index].as_os_str()) { return 1 }
        } else {
            if option.same(os_str_from_text("--standalone")) { return invalid_arguments() }
            match package.parse(args, mut index) {
                PackageOption.Invalid => { return invalid_arguments() },
                PackageOption.Accepted => {},
                PackageOption.Other => {
                    if option.is_empty() || option.as_bytes()[0usize] == b'-' { return invalid_arguments() }
                    inputs.push(path.path_from_os_str(option).to_path_buf())
                }
            }
        }
        index += 1usize
    }
    if inputs.is_empty() { inputs.push(path.path_buf_from_text(".")) }
    let input = inputs[0usize].as_path()
    let manifest = input.join("package.mettle")
    let is_package = if input.is_dir() { try regular_source(manifest.as_path()) } else { package_input(input) }
    let first_extra = if is_package { 1usize } else { 0usize }
    if package.package_only && !is_package {
        io.eprint("mettle: error[package]: package options need a package directory or package.mettle\n")
        return 2
    }
    var pages = List<NamedDocPage>()
    var seen = Map<path.PathBuf, Unit>()
    var status = 0i32
    if is_package {
        let directory = if input.is_dir() { input } else { input.parent().or_panic() }
        let directory = if directory.is_empty() { path.path_from_text(".") } else { directory }
        let entry = if let present(selected) = package.entry { args[selected].as_os_str().to_str().or_panic() } else { "main" }
        let graph = match take capture resolve_with(directory, entry, package.options) {
            success(graph) => take graph,
            failure(error) => { return try report_package_error(error) }
        }
        let library_dir = if let present(selected) = libraries { path.path_from_os_str(args[selected].as_os_str()) }
            else { path.path_from_text("") }
        let present(loaded) = take try load_graph(graph, library_dir, true) else { return 1 }
        for owner in 0usize..loaded.sources.len() {
            if loaded.sources[owner].file != owner { continue }
            let source = loaded.paths[owner].source.as_path()
            let name = try package_doc_name(loaded, graph, owner)
            if seen.insert(source.to_path_buf(), ()).is_none() {
                if !try document_file(source, name.as_slice(), private_items, false, mut pages) { status = 1 }
            }
        }
    }
    for next in first_extra..inputs.len() {
        let root = inputs[next].as_path()
        let directory = root.is_dir()
        var files = List<path.PathBuf>()
        if let failure(error) = take capture gather_doc_files(root, mut files) {
            let _ = try report_read_error(root, error)
            status = 1
            continue
        }
        files.sort()
        for file in files.as_slice() {
            let source = file.as_path()
            let canonical = try fs.canonicalize(source)
            if seen.insert(take canonical, ()).is_present() { continue }
            let relative = if directory {
                let success(relative) = capture source.strip_prefix(root) else { throw io.from_kind(io.ErrorKind.InvalidInput) }
                relative
            } else { path.path_from_os_str(source.file_name().or_panic()) }
            let name = doc_page_name(relative)
            if !try document_file(source, name.as_slice(), private_items, !is_package, mut pages) { status = 1 }
        }
    }
    let directory = if let present(selected) = output { path.path_from_os_str(args[selected].as_os_str()).to_path_buf() }
        else if input.is_dir() && inputs.len() == 1 { input.join("target/mettle/doc") }
        else { path.path_buf_from_text("target/mettle/doc") }
    status | (try publish_docs(directory.as_path(), pages))
}

fn file_identity(directory: i32, read name: [u8], flags: i32): (u64, u64) throws io.Error {
    let statx_ino = 256u32
    let inode_word = 4usize
    let device_word = 17usize
    let name = try cstring(name)
    var status = [0u64; 32]
    let received = unsafe { statx(directory, name.as_ptr(), flags, statx_ino, core.ptr.from_mut(status).cast<u64>()) }
    if received != 0 { throw io.last_os_error() }
    if ((status[0usize] as u32) & statx_ino) == 0 { throw io.from_kind(io.ErrorKind.Unsupported) }
    (status[inode_word], status[device_word])
}

fn lock_package_work(read target: path.Path): fs.File throws io.Error {
    try fs.create_dir_all(target)
    let named = target.join("mettle-package-work.lock")
    var options = fs.open_options()
    options.set_read(true)
    options.write(true)
    options.create(true)
    options.set_mode(384u32)
    let lock = try options.open(named)
    try lock.lock()
    let at_empty_path = 4096i32
    let at_fdcwd = -100i32
    let at_symlink_nofollow = 256i32
    let opened = try file_identity(lock.as_raw_fd(), b"", at_empty_path)
    let current = try file_identity(at_fdcwd, named.as_path().as_bytes(), at_symlink_nofollow)
    if opened != current { throw io.from_kind(io.ErrorKind.InvalidData) }
    take lock
}

fn clean_generated(read target: path.Path, dry_run: bool): i32 throws io.Error {
    match take capture fs.symlink_metadata(target) {
        success(metadata) => {
            if metadata.is_symlink() {
                io.eprint("mettle: error[io]: package target is a symlink\n")
                return 1
            }
        },
        failure(error) => {
            if !error.kind().is(io.ErrorKind.NotFound) { throw error }
        }
    }
    let guard = if dry_run { none } else { present(try lock_package_work(target)) }
    let generated = target.join("mettle")
    if try fs.try_exists(generated) {
        if !dry_run { try fs.remove_dir_all(generated) }
        let action = if dry_run { "would remove " } else { "removed " }
        var out = io.buf_writer(io.stdout())
        try out.write(f"mettle: {action}")
        try out.write_path(generated)
        try out.write("\n")
        try out.flush()
    }
    core.mem.drop(take guard)
    0
}

fn run_clean(read args: env.ArgsOs): i32 throws io.Error {
    var input: usize? = none
    var configured: path.PathBuf? = none
    var dry_run = false
    var index = 2usize
    while index < args.len() {
        let option = args[index].as_os_str()
        if option.same(os_str_from_text("--dry-run")) { dry_run = true }
        else if option.same(os_str_from_text("--cache-dir")) {
            index += 1usize
            if index == args.len() { return invalid_arguments() }
            configured = present(path.path_from_os_str(args[index].as_os_str()).to_path_buf())
        } else if option.is_empty() || option.as_bytes()[0usize] == b'-' || input.is_present() {
            return invalid_arguments()
        } else { input = present(index) }
        index += 1usize
    }
    let present(root) = take cache_root(configured) else {
        io.eprint("mettle: error[io]: no cache directory (use --cache-dir or METTLE_CACHE_DIR)\n")
        return 1
    }
    let usage = match take capture clear_store(root.as_path(), dry_run) {
        success(usage) => usage,
        failure(ClearError.Io(error)) => {
            let reason = error.message()
            io.eprint(f"mettle: error[io]: {reason}\n")
            return 1
        },
        failure(ClearError.Busy) => {
            io.eprint("mettle: error[io]: cache store has live build leases\n")
            return 1
        },
        failure(ClearError.Unexpected(entry)) => {
            var out = io.buf_writer(io.stderr())
            try out.write("mettle: error[io]: cache directory contains unexpected entry: ")
            try out.write_path(entry)
            try out.write("\n")
            try out.flush()
            return 1
        },
        failure(ClearError.NotStore) => {
            var out = io.buf_writer(io.stderr())
            try out.write("mettle: error[io]: ")
            try out.write_path(root)
            try out.write(" is not a mettle store in the native cache format; refusing to delete\n")
            try out.flush()
            return 1
        }
    }
    let action = if dry_run { "would remove" } else { "removed" }
    let entries = usage.entries
    let blobs = usage.blobs
    let bytes = usage.bytes
    var out = io.buf_writer(io.stdout())
    try out.write("mettle: cache ")
    try out.write_path(root)
    try out.write_line(f": {action} {entries} entries, {blobs} blobs, {bytes} bytes")
    try out.flush()
    if let present(selected) = input {
        let source = path.path_from_os_str(args[selected].as_os_str())
        let directory = if source.is_dir() { source } else { source.parent().or_panic() }
        let target = directory.join("target")
        match take capture clean_generated(target.as_path(), dry_run) {
            success(status) => { return status },
            failure(error) => {
                let reason = error.message()
                try report_path_io(target.as_path(), "clean", reason.as_text())
                return 1
            }
        }
    }
    0
}

fn push_lsp_issue(mut diagnostics: List<LspDiagnostic>, read bytes: [u8], span: Span,
    read phase: Text from static, read message: Text): Unit {
    var begin = if span.source == 0u32 { span.begin as usize } else { 0usize }
    if begin > bytes.len() { begin = bytes.len() }
    var end = if span.source == 0u32 { span.end as usize } else { 0usize }
    if end > bytes.len() { end = bytes.len() }
    if end <= begin {
        end = begin
        if end < bytes.len() {
            end += 1usize
            while end < bytes.len() && ((bytes[end] as u8) & 192u8) == 128u8 { end += 1usize }
        } else if begin != 0usize {
            begin -= 1usize
            while begin != 0usize && ((bytes[begin] as u8) & 192u8) == 128u8 { begin -= 1usize }
        }
    }
    diagnostics.push(LspDiagnostic(begin, end, 1usize, read phase, message.as_bytes().to_vec()))
}

fn lsp_document_diagnostics(read uri: [u8], read bytes: [u8], read library_dir: path.Path): List<LspDiagnostic> throws io.Error {
    var diagnostics = List<LspDiagnostic>()
    let parsed = parse(bytes, 0u32)
    if parsed.diagnostics.error_count != 0usize {
        for issue in parsed.diagnostics.issues.as_slice() {
            push_lsp_issue(mut diagnostics, bytes, issue.span, phase_name(issue.phase), issue.message)
        }
        return take diagnostics
    }
    let features = List<String>()
    let items = match take capture active_items(bytes, parsed, features, true) {
        success(items) => take items,
        failure(error) => {
            push_lsp_issue(mut diagnostics, bytes, error.span, check_phase_name(error.phase), error.message)
            return take diagnostics
        }
    }
    let name = path_from_uri(uri)
    let source = path.path_buf_from_bytes(name.as_slice())
    let canonical = match take capture fs.canonicalize(source) {
        success(absolute) => take absolute,
        failure(error) => {
            if !error.kind().is(io.ErrorKind.NotFound) { throw error }
            if source.is_absolute() { source.to_path_buf() } else { (try env.current_dir()).join(source) }
        }
    }
    let module_source = SourceModule(present(SourceFile(bytes.to_vec(), take parsed, List<(u32, usize)>())),
        0usize, Map<List<u8>, ModuleLink>(), 0usize, none, take items)
    let expansion = MacroSource(List<u8>(), List<Origin>())
    let present(loaded) = take try load_standalone_modules(take canonical, take module_source, take expansion, features, library_dir, true) else {
        push_lsp_issue(mut diagnostics, bytes, Span(0u32, 0u32, 0u32), "name", "could not load the document's module graph")
        return take diagnostics
    }
    match capture check_modules(loaded.sources, loaded.mounts, false, loaded.libraries) {
        failure(CompileError.Check(error)) => {
            push_lsp_issue(mut diagnostics, bytes, error.span, check_phase_name(error.phase), error.message)
        },
        failure(CompileError.Lower(LoweringError.Unsupported(span))) => {
            push_lsp_issue(mut diagnostics, bytes, span, "feature", "native lowering does not support this construct yet")
        },
        failure(CompileError.Lower(_)) => { throw io.from_kind(io.ErrorKind.InvalidData) },
        success(_) => ()
    }
    take diagnostics
}

fn read_lsp_header(mut input: io.BufferedReader<io.StdinLock>, mut packet: List<u8>): LspFrame? throws io.Error {
    packet.clear()
    while packet.len() < LSP_HEADER_BYTES {
        var ended = false
        while !ended && packet.len() < LSP_HEADER_BYTES {
            let available = try input.fill_buf()
            if available.is_empty() { return none }
            let remaining = LSP_HEADER_BYTES - packet.len()
            let limit = if remaining < available.len() { remaining } else { available.len() }
            var count = 0usize
            while count < limit {
                let byte = available[count]
                count += 1usize
                if byte == b'\n' { ended = true; break }
            }
            packet.extend_from_slice(available.split_at(count).0)
            input.consume(count)
        }
        if ended {
            match capture lsp_frame_extent(packet.as_slice()) {
                success(present(frame)) => { return present(frame) },
                success(none) => (),
                failure(_) => { return none }
            }
        }
    }
    none
}

fn run_lsp(read args: env.ArgsOs): i32 throws io.Error {
    var libraries: usize? = none
    var freestanding = false
    var index = 2usize
    while index < args.len() {
        let option = args[index].as_os_str()
        if option.same(os_str_from_text("--freestanding")) { freestanding = true }
        else if option.same(os_str_from_text("--library-dir")) {
            index += 1usize
            if index == args.len() { return 2 }
            libraries = present(index)
        } else if option.same(os_str_from_text("--target")) {
            index += 1usize
            if index == args.len() { return 2 }
            if !supported_target(args[index].as_os_str()) { return 1 }
        } else { return 2 }
        index += 1usize
    }
    let library_dir = if !freestanding && libraries.is_present() {
        path.path_from_os_str(args[libraries.or_panic()].as_os_str())
    } else { path.path_from_text("") }
    var input = io.buf_reader(io.stdin().lock())
    var output = io.buf_writer(io.stdout().lock())
    var packet = List<u8>()
    var session = lsp_session()
    while !session.finished() {
        let present(frame) = try read_lsp_header(mut input, mut packet) else { break }
        packet.resize(frame.end, 0u8)
        match take capture input.read_exact(packet.as_mut_slice().split_at_mut(frame.begin).1) {
            success(_) => (),
            failure(error) => {
                if error.kind().is(io.ErrorKind.UnexpectedEof) { break }
                throw error
            }
        }
        let body = packet.as_slice().split_at(frame.begin).1
        let update = session.receive(body, b"0.0.0")
        if let present(reply) = take update.reply {
            let framed = frame_lsp_message(reply.as_slice())
            try output.write_all(framed.as_slice())
            try output.flush()
        }
        if let present(uri) = take update.changed_uri {
            if let present(document) = session.document(uri.as_slice()) {
                let bytes = document.contents()
                let diagnostics = match take capture lsp_document_diagnostics(uri.as_slice(), bytes, library_dir) {
                    success(diagnostics) => take diagnostics,
                    failure(error) => {
                        var diagnostics = List<LspDiagnostic>()
                        let reason = error.message()
                        push_lsp_issue(mut diagnostics, bytes, Span(0u32, 0u32, 0u32), "io", reason.as_text())
                        take diagnostics
                    }
                }
                let reply = lsp_diagnostics(uri.as_slice(), document, diagnostics.as_slice())
                let framed = frame_lsp_message(reply.as_slice())
                try output.write_all(framed.as_slice())
                try output.flush()
            }
        }
    }
    session.exit_status()
}

fn write_tokens(mut out: Writer, read bytes: [u8], read tokens: [Token]): Unit throws io.Error {
    try out.write("{\n  \"aliases\": [],\n  \"functions\": [],\n  \"products\": [],\n  \"tokens\": [")
    var separator = false
    for token in tokens {
        if separator { try out.write(",") }
        separator = true
        let kind = reference_kind(token.kind)
        let begin = token.span.begin
        let end = token.span.end
        try out.write(f"\n    {{\n      \"begin\": {begin},\n      \"end\": {end},\n      \"kind\": {kind},\n      \"text\": \"")
        try inspection.write_json_text(mut out, read bytes[begin as usize..end as usize], token.kind.is(Kind.FormatPiece))
        try out.write("\"\n    }")
    }
    try out.write("\n  ]\n}\n")
}

@test
fn source_read_limit(): Unit throws io.Error {
    let empty_data = [0u8; 0]
    var empty = io.slice_reader(empty_data)
    let accepted = (try read_source(mut empty, 0usize)).or_panic()
    assert(accepted.is_empty(), "empty input exceeds zero limit")
    let array = [1u8, 2u8, 3u8, 4u8]
    let data = array.split_at(0usize).1
    var exact = io.slice_reader(data)
    let accepted = (try read_source(mut exact, data.len())).or_panic()
    assert(accepted.as_slice() == data, "exact-limit input changed")
    var over = io.slice_reader(data)
    assert((try read_source(mut over, data.len() - 1usize)).is_none(), "over-limit input accepted")
    var zero = io.slice_reader(data)
    assert((try read_source(mut zero, 0usize)).is_none(), "nonempty input accepted at zero limit")
}

@test
fn source_read_chunk_limit(): Unit throws io.Error {
    let array = [42u8; 4097]
    let data = array.split_at(0usize).1
    var exact = io.slice_reader(data)
    let accepted = (try read_source(mut exact, data.len())).or_panic()
    assert(accepted.as_slice() == data, "multi-chunk input changed")
    var over = io.slice_reader(data)
    assert((try read_source(mut over, 4096usize)).is_none(), "over-limit second chunk accepted")
}

fn run(): i32 throws io.Error {
    let args = env.args_os()
    if args.len() >= 2 && args[1].as_os_str().same(os_str_from_text("check")) {
        return try run_check(args)
    }
    if args.len() >= 2 && args[1].as_os_str().same(os_str_from_text("build")) {
        return try run_build(args, BuildCommand.Build)
    }
    if args.len() >= 2 && args[1].as_os_str().same(os_str_from_text("run")) {
        return try run_build(args, BuildCommand.Run)
    }
    if args.len() >= 2 && args[1].as_os_str().same(os_str_from_text("bench")) {
        return try run_build(args, BuildCommand.Bench)
    }
    if args.len() >= 2 && args[1].as_os_str().same(os_str_from_text("fmt")) {
        return try run_fmt(args)
    }
    if args.len() >= 2 && args[1].as_os_str().same(os_str_from_text("doc")) {
        return try run_doc(args)
    }
    if args.len() >= 2 && args[1].as_os_str().same(os_str_from_text("clean")) {
        return try run_clean(args)
    }
    if args.len() >= 2 && args[1].as_os_str().same(os_str_from_text("lsp")) {
        return try run_lsp(args)
    }
    let syntax = args.len() == 3 && args[1].as_os_str().same(std.ffi.os_str_from_text("syntax"))
    let syntax_tree = args.len() == 3 && args[1].as_os_str().same(std.ffi.os_str_from_text("syntax-tree"))
    let tokens = args.len() == 3 && args[1].as_os_str().same(std.ffi.os_str_from_text("tokens"))
    if args.len() != 2 && !syntax && !syntax_tree && !tokens {
        io.eprint("usage: mettle-selfhost [tokens|syntax|check] INPUT\n")
        return 2
    }
    let source = path.path_from_os_str(args[if args.len() == 3 { 2usize } else { 1usize }].as_os_str())
    if (tokens || syntax) && package_input(source) {
        io.eprint("mettle: error[package]: only 'check', 'lint' and 'build' accept a package\n")
        return 2
    }
    let loaded = match take capture load_source(source) {
        success(content) => take content,
        failure(error) => {
            if tokens || syntax { return try report_read_error(source, error) }
            throw error
        }
    }
    let present(bytes) = loaded else { io.eprint("error[limit] 0:0 source file must be smaller than 4 GiB\n"); return 1 }
    if syntax {
        let parsed = parse(bytes.as_slice(), 0u32)
        let recovered = parsed.diagnostics.error_count != 0usize
        let projected = if recovered {
            capture project_recovered(parsed, bytes.as_slice())
        } else {
            capture project(parsed, bytes.as_slice())
        }
        let view = match take projected {
            success(view) => take view,
            failure(error) => {
                if recovered { return try report_source(source, bytes.as_slice(), parsed.diagnostics, List<Origin>().as_slice()) }
                match error {
                    InspectionError.Unsupported(_, span) => {
                        var diagnostics = Diagnostics()
                        diagnostics.report(Phase.Feature, span, "native inspection does not support this syntax yet")
                        return try report_source(source, bytes.as_slice(), diagnostics, List<Origin>().as_slice())
                    },
                    InspectionError.InvalidTree => {
                        io.eprint("mettle: error[internal]: cannot inspect a valid native syntax tree\n")
                        return 1
                    }
                }
            }
        }
        var out = io.buf_writer(io.stdout())
        try inspection.write_inspection(mut out, view)
        try out.flush()
        return try report_source(source, bytes.as_slice(), parsed.diagnostics, List<Origin>().as_slice())
    }
    if syntax_tree {
        let result = parse(bytes.as_slice(), 0u32)
        var out = io.buf_writer(io.stdout())
        var index = 0usize
        for node in result.nodes.as_slice() {
            let kind = node_name(node.kind)
            let begin = node.span.begin
            let end = node.span.end
            let first = node.children.begin
            let last = node.children.end
            let operation = match node.operation { present(value) => value as i64, none => -1i64 }
            let semicolon = if node.semicolon { 1u32 } else { 0u32 }
            try out.write_line(f"node {index} {kind} {begin} {end} {first} {last} {operation} {semicolon}")
            index += 1
        }
        for child in result.children.as_slice() {
            let value = child.index
            try out.write_line(f"edge {value}")
        }
        for token in result.tokens.as_slice() {
            let kind = reference_kind(token.kind)
            let begin = token.span.begin
            let end = token.span.end
            try out.write_line(f"token {kind} {begin} {end}")
        }
        try out.flush()
        return report(result.diagnostics)
    }
    let result = tokenize(bytes.as_slice(), 0u32)
    var out = io.buf_writer(io.stdout())
    if tokens {
        try write_tokens(mut out, bytes.as_slice(), result.tokens.as_slice())
        try out.flush()
        return try report_source(source, bytes.as_slice(), result.diagnostics, List<Origin>().as_slice())
    }
    for token in result.tokens.as_slice() {
        let kind = reference_kind(token.kind)
        let begin = token.span.begin
        let end = token.span.end
        try out.write_line(f"{kind} {begin} {end}")
    }
    try out.flush()
    report(result.diagnostics)
}

fn main(): i32 {
    match take capture run() {
        success(code) => code,
        failure(error) => { let message = error.message(); io.eprint(f"{message}\n"); 1 }
    }
}
