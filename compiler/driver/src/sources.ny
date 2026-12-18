import std.{ fs, io, path }
import std.ffi.os_str_from_text
import alloc.hash_map.Map
import alloc.string.{ String, from_text }
import alloc.vec.List
import core.clone.Clone
import core.text.Text
import nylon_foundation.Span
import nylon_packages.{ PackageGraph, ResolvedPackage }
import nylon_pipeline.{ CheckError, CheckPhase, LibraryRoot, ModuleLink, ModuleVisibility, SourceFile, SourceModule, active_items, expand_modules, imported_module_candidates, library_references, module_declarations, refresh_inline_items, shadows_library, source_file }
import nylon_syntax.{ NodeKind, parse, parse_expanded }
import nylon_syntax.macros.Origin
import super.{ MacroSource, load_source, report_check_error, report_module_error, report_read_error, report_source }
import super.host_tools.plan_host_tools

fn load_module(read source: path.Path, index: usize, package_index: usize, parent: usize?,
    read features: List<String>, debug_assertions: bool,
    read overrides: Map<path.PathBuf, List<u8>>, quiet: bool = false): (SourceModule, MacroSource)? throws io.Error {
    if index > 4294967295usize {
        if !quiet { io.eprint("error[limit]: source indices exceed the 32-bit span representation\n") }
        return none
    }
    let bytes = if let present(live) = overrides.get(source.to_path_buf()) {
        if live.len() > 4294967295usize {
            if !quiet { io.eprint("error[limit] 0:0 source file must be smaller than 4 GiB\n") }
            return none
        }
        live.as_slice().to_vec()
    } else {
        let loaded = match take capture load_source(source) {
            success(content) => take content,
            failure(error) => {
                if !quiet { let _ = try report_read_error(source, error) }
                return none
            }
        }
        let present(file_bytes) = loaded else {
            if !quiet { io.eprint("error[limit] 0:0 source file must be smaller than 4 GiB\n") }
            return none
        }
        take file_bytes
    }
    let parsed = parse(bytes.as_slice(), index as u32)
    let no_origins = List<Origin>()
    if !quiet {
        if try report_source(source, bytes.as_slice(), parsed.diagnostics, no_origins.as_slice()) != 0 { return none }
    } else if parsed.diagnostics.error_count != 0usize {
        return none
    }
    let items = match take capture active_items(bytes.as_slice(), parsed, features, debug_assertions) {
        success(items) => take items,
        failure(error) => {
            if !quiet { let _ = try report_check_error(source, bytes.as_slice(), error, no_origins.as_slice()) }
            return none
        }
    }
    present((SourceModule(present(SourceFile(take bytes, take parsed, List<(u32, usize)>())),
        index, Map<List<u8>, ModuleLink>(), package_index, parent, take items),
        MacroSource(List<u8>(), List<Origin>())))
}

pub parent fn mount_name(read name: Text): List<u8> {
    var bytes = name.as_bytes().to_vec()
    for index in 0usize..bytes.len() {
        if bytes[index] == b'-' { bytes[index] = b'_' }
    }
    bytes
}

fn package_mounts(read graph: PackageGraph, read source_indices: List<usize?>): List<Map<List<u8>, usize>> {
    var mounts = List<Map<List<u8>, usize>>()
    // usize.MAX marks a name two libraries share; optional map values do not lower natively yet.
    var roots = Map<List<u8>, usize>()
    for index in 0usize..graph.packages.len() {
        var aliases = Map<List<u8>, usize>()
        let present(source_index) = source_indices[index] else {
            mounts.push(take aliases)
            continue
        }
        let package = read graph.packages[index]
        let name = mount_name(package.name.as_text())
        if package.is_library {
            if roots.contains_key(name) { let _ = roots.insert(take name, usize.MAX) }
            else { let _ = roots.insert(take name, source_index + 0usize) }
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
        let index = root.value
        if index != usize.MAX {
            if !mounts[0].contains_key(root.key) {
                let _ = mounts[0].insert(root.key.as_slice().to_vec(), index)
            }
        }
    }
    mounts
}

pub parent fn regular_source(read source: path.Path): bool throws io.Error {
    match take capture fs.metadata(source) {
        success(info) => info.is_file(),
        failure(error) => match error.kind() {
            io.ErrorKind.NotFound | io.ErrorKind.NotADirectory => false,
            _ => { throw error }
        }
    }
}

pub parent type ModulePath {
    pub parent source: path.PathBuf
    pub parent children: path.PathBuf
    pub parent expansion: MacroSource
}

pub parent type PackageSources {
    pub parent sources: List<SourceModule>
    pub parent paths: List<ModulePath>
    pub parent mounts: List<Map<List<u8>, usize>>
    pub parent libraries: Map<List<u8>, usize>
    pub parent executable: bool
    pub parent root_assemblies: List<u32>
    pub parent root_features: List<String>
    pub parent package_features: List<List<String>>
}

pub parent fn load_graph(read graph: PackageGraph, read library_dir: path.Path, debug_assertions: bool,
    harness_build: bool = false, quiet: bool = false): PackageSources? throws io.Error {
    let host_tools = plan_host_tools(graph)
    if !host_tools.scripts.is_empty() || !host_tools.macros.is_empty() {
        if !quiet { io.eprint("nylon: error[feature]: native compilation does not execute build scripts or procedural macros yet\n") }
        return none
    }
    let no_overrides = Map<path.PathBuf, List<u8>>()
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
                if !quiet { io.eprint("nylon: error[internal]: selected target package has no source entry\n") }
                return none
            }
        }
        if seen.insert(source.to_path_buf(), ()).is_present() {
            if !quiet { io.eprint("error[name]: source file has more than one module identity\n") }
            return none
        }
        let index = sources.len()
        let present((module_source, expansion)) = try load_module(source, index, package_index, none, package.features, debug_assertions, no_overrides, quiet) else { return none }
        paths.push(ModulePath(source.to_path_buf(), source.parent().or_panic().to_path_buf(), take expansion))
        sources.push(take module_source)
        source_indices.push(present(index))
    }
    var loaded = PackageSources(take sources, take paths, package_mounts(graph, source_indices),
        Map<List<u8>, usize>(), !graph.packages[0usize].is_library, List<u32>(), List<String>(), List<List<String>>())
    if !try discover_modules(mut loaded, mut seen, graph.packages.as_slice(), List<String>(),
        library_dir, debug_assertions, harness_build, no_overrides, quiet) { return none }
    present(take loaded)
}

fn discover_modules(mut loaded: PackageSources, mut seen: Map<path.PathBuf, Unit>,
    read packages: [ResolvedPackage], read standalone_features: List<String>,
    read library_dir: path.Path, debug_assertions: bool, harness_build: bool,
    read overrides: Map<path.PathBuf, List<u8>>, quiet: bool = false): bool throws io.Error {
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
                if !quiet { let _ = try report_module_error(loaded, owner, error) }
                return false
            }
        }
        for declaration in take declarations {
            if loaded.sources[owner].modules.contains_key(declaration.name) {
                if !quiet {
                    let _ = try report_module_error(loaded, owner,
                        CheckError(CheckPhase.Name, declaration.span, "duplicate module"))
                }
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
                        if !quiet { let _ = try report_module_error(loaded, owner, error) }
                        return false
                    }
                }
                let _ = loaded.sources[owner].modules.insert(take declaration.name, ModuleLink(index, declaration.visibility))
                loaded.paths.push(ModulePath(path.PathBuf.new(), take directory, MacroSource(List<u8>(), List<Origin>())))
                loaded.sources.push(SourceModule(none, file, Map<List<u8>, ModuleLink>(), package_index, present(owner), take items))
                continue
            }
            var filename = declaration.name.as_slice().to_vec()
            filename.extend_from_slice(b".ny")
            let flat = loaded.paths[owner].children.join(path.path_buf_from_bytes(filename.as_slice()))
            let nested = directory.join("module.ny")
            let flat_exists = try regular_source(flat.as_path())
            let nested_exists = try regular_source(nested.as_path())
            if flat_exists == nested_exists {
                let reason = if flat_exists { "external module matches both source paths" }
                    else { "external module source file does not exist" }
                if !quiet {
                    let _ = try report_module_error(loaded, owner,
                        CheckError(CheckPhase.Name, declaration.span, reason))
                }
                return false
            }
            let source = try fs.canonicalize(if flat_exists { flat.as_path() } else { nested.as_path() })
            if seen.insert(source.to_path_buf(), ()).is_present() {
                if !quiet {
                    let _ = try report_module_error(loaded, owner,
                        CheckError(CheckPhase.Name, declaration.span, "source file has more than one module identity"))
                }
                return false
            }
            let present((module_source, expansion)) = try load_module(source.as_path(), index, package_index, present(owner), features, debug_assertions, overrides, quiet) else { return false }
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
            filename.extend_from_slice(b".ny")
            let flat = loaded.paths[target_owner].children.join(path.path_buf_from_bytes(filename.as_slice()))
            let nested = directory.join("module.ny")
            let flat_exists = try regular_source(flat.as_path())
            let nested_exists = try regular_source(nested.as_path())
            if !flat_exists && !nested_exists { continue }
            if flat_exists && nested_exists {
                if !quiet {
                    let _ = try report_module_error(loaded, target_owner,
                        CheckError(CheckPhase.Name, candidate_span, "external module matches both source paths"))
                }
                return false
            }
            let source = try fs.canonicalize(if flat_exists { flat.as_path() } else { nested.as_path() })
            if seen.insert(source.to_path_buf(), ()).is_present() { continue }
            let index = loaded.sources.len()
            let target_pkg = loaded.sources[target_owner].package_index
            let target_features = if target_pkg < packages.len() { read packages[target_pkg].features }
                else if packages.is_empty() && target_pkg == 0usize { read standalone_features }
                else { read no_features }
            let present((module_source, expansion)) = try load_module(source.as_path(), index, target_pkg, present(target_owner), target_features, debug_assertions, overrides, quiet) else { return false }
            let _ = loaded.sources[target_owner].modules.insert(take candidate_name, ModuleLink(index, ModuleVisibility.Private))
            loaded.paths.push(ModulePath(take source, take directory, take expansion))
            loaded.sources.push(take module_source)
        }
        if mount_libraries {
            var references = library_references(source_file(loaded.sources, owner), loaded.sources[owner].items)
            // `core`'s methods on built-in types (`slice.get`, `.iter()`) need no import.
            if owner == 0usize { references.push((LibraryRoot.Core, Span(0u32, 0u32, 0u32))) }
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
                    if !quiet {
                        let _ = try report_module_error(loaded, owner,
                            CheckError(CheckPhase.Name, span, "native library dependency must follow core <- alloc <- std"))
                    }
                    return false
                }
                if loaded.libraries.contains_key(spelling) { continue }
                let directory = library_dir.join(root.spelling())
                let entry = directory.join("module.ny")
                if !try regular_source(entry.as_path()) {
                    if !quiet {
                        let _ = try report_module_error(loaded, owner,
                            CheckError(CheckPhase.Name, span, "native library root requires NAME/module.ny in --library-dir"))
                    }
                    return false
                }
                let canonical = try fs.canonicalize(entry.as_path())
                if seen.insert(canonical.to_path_buf(), ()).is_present() {
                    if !quiet {
                        let _ = try report_module_error(loaded, owner,
                            CheckError(CheckPhase.Name, span, "source file has more than one module identity"))
                    }
                    return false
                }
                let index = loaded.sources.len()
                let present((module_source, expansion)) = try load_module(canonical.as_path(), index, library_package, none, no_features, debug_assertions, overrides, quiet) else { return false }
                let _ = loaded.libraries.insert(take spelling, index)
                loaded.paths.push(ModulePath(take canonical, take directory, take expansion))
                loaded.sources.push(take module_source)
            }
        }
        owner += 1usize
    }
    try expand_loaded(mut loaded, packages, standalone_features, debug_assertions, harness_build, quiet)
}

fn remap_origin_span(read previous: [Origin], span: Span): Span {
    if previous.is_empty() { return span }
    let offset = span.begin as usize
    var best = 0usize
    for idx in 0usize..previous.len() {
        if previous[idx].start <= offset { best = idx } else { break }
    }
    let entry = previous[best]
    if let present(inv) = entry.invocation { return inv }
    let delta = if offset >= entry.start { (offset - entry.start) as u32 } else { 0u32 }
    let length = if span.end >= span.begin { span.end - span.begin } else { 0u32 }
    Span(entry.spelling.source, entry.spelling.begin + delta, entry.spelling.begin + delta + length)
}

fn compose_origins(read previous: [Origin], read current: [Origin]): List<Origin> {
    var composed = List<Origin>()
    for entry in current {
        let spelling = remap_origin_span(previous, entry.spelling)
        let invocation = if let present(inv) = entry.invocation {
            present(remap_origin_span(previous, inv))
        } else { none }
        composed.push(Origin(entry.start, spelling, invocation, entry.reference))
    }
    composed
}

fn expand_loaded(mut loaded: PackageSources, read packages: [ResolvedPackage],
    read standalone_features: List<String>, debug_assertions: bool, harness_build: bool, quiet: bool = false): bool throws io.Error {
    var feature_sets = List<List<String>>()
    if packages.is_empty() {
        feature_sets.push(standalone_features.clone())
    } else {
        for package in packages { feature_sets.push(package.features.clone()) }
    }
    loaded.package_features = feature_sets.clone()
    if harness_build { loaded.root_features = feature_sets[0usize].clone() }
    let no_features = List<String>()
    var converged = false
    var last_changed = 0usize
    for _pass in 0usize..257usize {
        var detail = from_text("")
        let expansions = match take capture expand_modules(loaded.sources, loaded.mounts, loaded.libraries,
            feature_sets, debug_assertions, mut detail) {
            success(result) => take result,
            failure(error) => {
                if !quiet { let _ = try report_module_error(loaded, error.span.source as usize, error, detail.as_text()) }
                return false
            }
        }
        var changed = false
        var index = 0usize
        for candidate in take expansions {
            let current = index
            index += 1usize
            let present((expansion, references)) = take candidate else { continue }
            changed = true
            last_changed = current
            let package_index = loaded.sources[current].package_index
            let features = if package_index < feature_sets.len() { read feature_sets[package_index] } else { read no_features }
            let syntax = parse_expanded(expansion.bytes.as_slice(), current as u32, expansion.assemblies.as_slice())
            if syntax.diagnostics.error_count != 0usize {
                if !quiet {
                    let original = source_file(loaded.sources, current).bytes.as_slice()
                    let source = loaded.paths[current].source.as_path()
                    let _ = try report_source(source, original, syntax.diagnostics, expansion.origins.as_slice())
                }
                return false
            }
            let items = match take capture active_items(expansion.bytes.as_slice(), syntax, features, debug_assertions) {
                success(items) => take items,
                failure(error) => {
                    if !quiet {
                        let original = source_file(loaded.sources, current).bytes.as_slice()
                        let source = loaded.paths[current].source.as_path()
                        let _ = try report_check_error(source, original, error, expansion.origins.as_slice())
                    }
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
            if loaded.paths[current].expansion.origins.is_empty() {
                loaded.paths[current].expansion = MacroSource(take previous_bytes, take expansion.origins)
            } else {
                let composed = compose_origins(loaded.paths[current].expansion.origins.as_slice(), expansion.origins.as_slice())
                loaded.paths[current].expansion.origins = take composed
            }
            if current == 0usize && harness_build { loaded.root_assemblies = take expansion.assemblies }
            if let failure(error) = capture refresh_inline_items(mut loaded.sources, current, features, debug_assertions) {
                if !quiet { let _ = try report_module_error(loaded, current, error) }
                return false
            }
        }
        if !changed {
            converged = true
            break
        }
    }
    if !converged {
        // An invocation still present after every pass recurses past the nesting limit.
        var remaining: Span? = none
        for candidate in source_file(loaded.sources, last_changed).syntax.nodes.as_slice() {
            if !candidate.kind.is(NodeKind.MacroInvocation) { continue }
            if let present(found) = remaining, found.begin <= candidate.span.begin { continue }
            remaining = present(candidate.span)
        }
        // Report it at the outermost source invocation that the expansions came from.
        let origins = loaded.paths[last_changed].expansion.origins.as_slice()
        if let present(span) = remaining, !origins.is_empty() {
            var lo = 0usize
            var hi = origins.len()
            while lo < hi {
                let mid = lo + (hi - lo) / 2usize
                if origins[mid].start <= span.begin as usize { lo = mid + 1usize } else { hi = mid }
            }
            let index = lo
            if index > 0usize, let present(call) = origins[index - 1usize].invocation {
                if !quiet {
                    let error = CheckError(CheckPhase.Macro, call, "macro recursion limit of 256 exceeded")
                    let unmapped = List<Origin>()
                    let _ = try report_check_error(loaded.paths[last_changed].source.as_path(),
                        loaded.paths[last_changed].expansion.bytes.as_slice(), error, unmapped.as_slice())
                }
                return false
            }
        }
        let error = if let present(span) = remaining {
            CheckError(CheckPhase.Macro, span, "macro recursion limit of 256 exceeded")
        } else {
            CheckError(CheckPhase.Macro, Span(last_changed as u32, 0u32, 0u32), "macro expansion did not converge within 257 passes")
        }
        if !quiet { let _ = try report_module_error(loaded, last_changed, error) }
        return false
    }
    true
}

pub parent fn load_single_graph(read source: path.Path, read features: List<String>, read library_dir: path.Path,
    debug_assertions: bool, harness_build: bool = false, quiet: bool = false): PackageSources? throws io.Error {
    let no_overrides = Map<path.PathBuf, List<u8>>()
    let present((module_source, expansion)) = try load_module(source, 0, 0, none, features, debug_assertions, no_overrides, quiet) else { return none }
    let canonical = try fs.canonicalize(source)
    try load_standalone_modules_with_overrides(take canonical, take module_source, take expansion, features, library_dir,
        debug_assertions, no_overrides, harness_build, quiet)
}

pub parent fn load_standalone_modules(take canonical: path.PathBuf, take module_source: SourceModule, take expansion: MacroSource,
    read features: List<String>, read library_dir: path.Path, debug_assertions: bool,
    harness_build: bool = false, quiet: bool = false): PackageSources? throws io.Error {
    let no_overrides = Map<path.PathBuf, List<u8>>()
    try load_standalone_modules_with_overrides(take canonical, take module_source, take expansion, features, library_dir,
        debug_assertions, no_overrides, harness_build, quiet)
}

pub parent fn load_standalone_modules_with_overrides(take canonical: path.PathBuf, take module_source: SourceModule, take expansion: MacroSource,
    read features: List<String>, read library_dir: path.Path, debug_assertions: bool,
    read overrides: Map<path.PathBuf, List<u8>>, harness_build: bool = false, quiet: bool = false): PackageSources? throws io.Error {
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
        List<u32>(), List<String>(), List<List<String>>())
    if !try discover_modules(mut loaded, mut seen, List<ResolvedPackage>().as_slice(), features, library_dir,
        debug_assertions, harness_build, overrides, quiet) { return none }
    present(take loaded)
}
