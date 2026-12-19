import std.{ fs, io, path }
import std.ffi.os_str_from_text
import alloc.hash_map.Map
import alloc.string.{ String, from_text }
import alloc.vec.List
import core.clone.Clone
import core.text.Text
import std.macros.format
import nylon_foundation.Span
import nylon_packages.{ PackageGraph, ResolvedPackage }
import nylon_pipeline.{ CheckError, CheckPhase, LibraryRoot, ModuleLink, ModuleVisibility, SourceFile, SourceModule, active_items, expand_modules, imported_module_candidates, library_references, module_declarations, refresh_inline_items, shadows_library, source_file }
import nylon_syntax.{ Kind, NodeKind, Parsed, SyntaxNode, Token, parse, parse_expanded, tokenize }
import nylon_syntax.macros.{ Edit, GeneratedText, Origin, apply, generated_edit }
import super.{ MacroSource, load_source, report_check_error, report_module_error, report_read_error, report_source }
import super.artifacts.{ BuildArtifact, build_llvm }
import super.host_tools.{ HostModule, HostPlan, HostResult, HostTool, MacroToken, encode_macro_request, generated_file, has_name, macro_kind, parse_macro_response, parse_script, plan_host_tools, run_tool, tool_error }
import nylon_backend_llvm.{ OptLevel, OverflowChecks, Target, hosted_target }

fn load_module(read source: path.Path, index: usize, package_index: usize, parent: usize?,
    read features: List<String>, debug_assertions: bool,
    read overrides: Map<path.PathBuf, List<u8>>, quiet: bool = false,
    target: Target = hosted_target()): (SourceModule, MacroSource)? throws io.Error {
    if index > 4294967295usize {
        if !quiet { io.eprint("error[limit]: source indices exceed the 32-bit span representation [N2518]\n") }
        return none
    }
    let bytes = if let present(live) = overrides.get(source.to_path_buf()) {
        if live.len() > 4294967295usize {
            if !quiet { io.eprint("error[limit] 0:0 source file must be smaller than 4 GiB [N2514]\n") }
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
            if !quiet { io.eprint("error[limit] 0:0 source file must be smaller than 4 GiB [N2514]\n") }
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
    let items = match take capture active_items(bytes.as_slice(), parsed, features, debug_assertions, none, target) {
        success(items) => take items,
        failure(error) => {
            if !quiet { let _ = try report_check_error(source, bytes.as_slice(), error, no_origins.as_slice()) }
            return none
        }
    }
    present((SourceModule(present(SourceFile(take bytes, take parsed, List<(u32, usize)>())),
        index, Map<List<u8>, ModuleLink>(), package_index, parent, take items, target.ordinal()),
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
    pub parent link_libraries: List<String>
}

fn host_mounts(read graph: PackageGraph, read indices: List<usize?>): List<Map<List<u8>, usize>> {
    var mounts = List<Map<List<u8>, usize>>()
    for index in 0usize..graph.packages.len() {
        var aliases = Map<List<u8>, usize>()
        if let present(source) = indices[index] {
            let package = read graph.packages[index]
            let _ = aliases.insert(mount_name(package.name.as_text()), source)
            for edge in package.dependencies.as_slice() {
                if edge.is_host, let present(dependency) = indices[edge.package] {
                    let _ = aliases.insert(mount_name(edge.name.as_text()), dependency)
                }
            }
        }
        mounts.push(take aliases)
    }
    mounts
}

fn host_dependencies(read graph: PackageGraph, owner: usize, mut indices: List<usize?>): Unit {
    for edge in graph.packages[owner].dependencies.as_slice() {
        if !edge.is_host || indices[edge.package].is_present() ||
            !graph.packages[edge.package].is_host || !graph.packages[edge.package].is_library { continue }
        indices[edge.package] = present(usize.MAX)
        host_dependencies(graph, edge.package, mut indices)
    }
}

fn load_host_tool(read graph: PackageGraph, read tool: HostTool, read library_dir: path.Path,
    debug_assertions: bool, read host_results: List<HostResult?>, is_macro: bool): PackageSources? throws io.Error {
    var indices = List<usize?>()
    for _ in 0usize..graph.packages.len() { indices.push(none) }
    indices[tool.package] = present(0usize)
    host_dependencies(graph, tool.package, mut indices)
    var sources = List<SourceModule>()
    var paths = List<ModulePath>()
    var seen = Map<path.PathBuf, Unit>()
    let no_overrides = Map<path.PathBuf, List<u8>>()
    let package = read graph.packages[tool.package]
    let features = if !is_macro, let present(result) = host_results[tool.package].as_view() { read result.features } else { read package.features }
    let present((root, expansion)) = try load_module(tool.source.as_path(), 0usize, tool.package, none,
        features, debug_assertions, no_overrides) else { return none }
    let _ = seen.insert(tool.source.to_path_buf(), ())
    paths.push(ModulePath(tool.source.to_path_buf(), tool.source.parent().or_panic().to_path_buf(), take expansion))
    sources.push(take root)
    for index in 0usize..indices.len() {
        if index == tool.package || indices[index].is_none() { continue }
        let present(entry) = graph.packages[index].entry.as_view() else { continue }
        let source_index = sources.len()
        let features = if let present(result) = host_results[index].as_view() { read result.features } else { read graph.packages[index].features }
        let present((module_source, expansion)) = try load_module(entry.as_path(), source_index, index, none,
            features, debug_assertions, no_overrides) else { return none }
        if seen.insert(entry.to_path_buf(), ()).is_present() { continue }
        indices[index] = present(source_index)
        paths.push(ModulePath(entry.to_path_buf(), entry.parent().or_panic().to_path_buf(), take expansion))
        sources.push(take module_source)
    }
    var loaded = PackageSources(take sources, take paths, host_mounts(graph, indices), Map<List<u8>, usize>(),
        true, List<u32>(), List<String>(), List<List<String>>(), List<String>())
    for index in 0usize..indices.len() {
        if index == tool.package || indices[index].is_none() { continue }
        let present(result) = host_results[index].as_view() else { continue }
        for library in result.libraries.as_slice() {
            if !has_name(loaded.link_libraries, library.as_text()) { loaded.link_libraries.push(from_text(library.as_text())) }
        }
        for generated in result.modules.as_slice() {
            let spelling = mount_name(generated.name.as_text())
            if loaded.mounts[tool.package].contains_key(spelling) || loaded.mounts[index].contains_key(spelling) ||
                shadows_library(loaded.sources, 0usize, spelling) {
                tool_error(tool, is_macro, format(f"module '{generated.name.as_text()}' collides with another root module").as_text())
                return none
            }
            let source_index = loaded.sources.len()
            let present((module_source, expansion)) = try load_module(generated.source.as_path(), source_index, index, none,
                result.features, debug_assertions, no_overrides) else { return none }
            if seen.insert(generated.source.to_path_buf(), ()).is_present() {
                tool_error(tool, is_macro, format(f"module '{generated.name.as_text()}' collides with another root module").as_text())
                return none
            }
            let _ = loaded.mounts[tool.package].insert(spelling.as_slice().to_vec(), source_index + 0usize)
            let _ = loaded.mounts[index].insert(take spelling, source_index)
            loaded.paths.push(ModulePath(generated.source.to_path_buf(), generated.source.parent().or_panic().to_path_buf(), take expansion))
            loaded.sources.push(take module_source)
        }
    }
    var feature_sets = List<List<String>>()
    for index in 0usize..graph.packages.len() {
        if index != tool.package || !is_macro, let present(result) = host_results[index].as_view() { feature_sets.push(result.features.clone()) }
        else { feature_sets.push(graph.packages[index].features.clone()) }
    }
    if !try discover_modules(mut loaded, mut seen, graph.packages.as_slice(), List<String>(), library_dir,
        debug_assertions, false, no_overrides, false, List<HostTool>(), "debug", feature_sets) { return none }
    present(take loaded)
}

fn build_host_tool(read graph: PackageGraph, read tool: HostTool, read library_dir: path.Path,
    debug_assertions: bool, read host_results: List<HostResult?>, is_macro: bool): bool throws io.Error {
    let parent = tool.binary.parent().or_panic()
    match take capture fs.create_dir_all(parent) {
        success(_) => {},
        failure(error) => {
            tool_error(tool, is_macro, format(f"cannot create host work directory: {error.message()}").as_text())
            return false
        }
    }
    let present(loaded) = try load_host_tool(graph, tool, library_dir, debug_assertions, host_results, is_macro) else {
        let message = if is_macro { "compiling the program failed" } else { "compiling the script failed" }
        tool_error(tool, is_macro, message)
        return false
    }
    let checks = if debug_assertions { OverflowChecks.On } else { OverflowChecks.Off }
    let opt = if debug_assertions { OptLevel.Debug } else { OptLevel.Release }
    let clang = path.path_from_text("clang++")
    if try build_llvm(loaded, tool.binary.as_path(), checks, opt, BuildArtifact.Executable, clang) != 0 {
        let message = if is_macro { "compiling the program failed" } else { "compiling the script failed" }
        tool_error(tool, is_macro, message)
        return false
    }
    true
}

fn empty_results(read graph: PackageGraph): List<HostResult?> {
    var results = List<HostResult?>()
    for _ in 0usize..graph.packages.len() { results.push(none) }
    results
}

fn features_with(read features: List<String>, read added: List<String>): List<String> {
    var values = features.clone()
    for value in added.as_slice() {
        if !has_name(values, value.as_text()) { values.push(from_text(value.as_text())) }
    }
    values
}

fn script_error(read scripts: List<HostTool>, owner: usize, read message: Text): Unit {
    for tool in scripts.as_slice() {
        if tool.package == owner { tool_error(tool, false, message); return }
    }
    io.eprint(f"nylon: error[build]: {message} [N0461]\n")
}

fn run_scripts(read graph: PackageGraph, read plan: HostPlan, read library_dir: path.Path,
    debug_assertions: bool, mut results: List<HostResult?>): bool throws io.Error {
    for tool in plan.scripts.as_slice() {
        if !try build_host_tool(graph, tool, library_dir, debug_assertions, results, false) { return false }
        let profile = if debug_assertions { "debug" } else { "release" }
        if tool.out.exists() {
            match take capture fs.remove_dir_all(tool.out) {
                success(_) => {},
                failure(error) => { tool_error(tool, false, format(f"cannot clean output: {error.message()}").as_text()); return false }
            }
        }
        match take capture fs.create_dir_all(tool.out) {
            success(_) => {},
            failure(error) => { tool_error(tool, false, format(f"cannot create output: {error.message()}").as_text()); return false }
        }
        let output = match take capture run_tool(tool, profile, false, b"") {
            success(value) => match take value {
                success(output) => take output,
                failure(message) => { tool_error(tool, false, message.as_text()); return false }
            },
            failure(error) => { tool_error(tool, false, error.message()); return false }
        }
        let declared = match take parse_script(String.from_utf8_lossy(output.as_slice()).as_text()) {
            success(value) => value,
            failure(message) => { tool_error(tool, false, message.as_text()); return false }
        }
        var modules = List<HostModule>()
        for generated in declared.modules.as_slice() {
            for prior in modules.as_slice() {
                if prior.name.as_text() == generated.name.as_text() {
                    tool_error(tool, false, format(f"module '{generated.name.as_text()}' collides with another root module").as_text())
                    return false
                }
            }
            let present(source) = generated_file(tool, generated.name.as_text(), generated.file.as_text()) else { return false }
            modules.push(HostModule(from_text(generated.name.as_text()), take source))
        }
        let features = features_with(graph.packages[tool.package].features, declared.features)
        results[tool.package] = present(HostResult(take modules, take features, take declared.libraries))
    }
    true
}

fn syntax_child(read syntax: Parsed, node: SyntaxNode, offset: u32): SyntaxNode {
    syntax.nodes[syntax.children[(node.children.begin + offset) as usize].index as usize]
}

fn macro_name(read bytes: [u8], read syntax: Parsed, invocation: SyntaxNode): List<u8>? {
    let count = invocation.children.end - invocation.children.begin
    if count < 2u32 { return none }
    var leaf = if invocation.operation.is_present() { syntax_child(syntax, invocation, 0u32) }
        else {
            var offset = 0u32
            while offset + 2u32 < count {
                let prefix = syntax_child(syntax, invocation, offset)
                if !prefix.kind.is(NodeKind.Attribute) && !prefix.kind.is(NodeKind.Visibility) { return none }
                offset += 1u32
            }
            syntax_child(syntax, invocation, offset)
        }
    if leaf.kind.is(NodeKind.TypeName) && leaf.children.end - leaf.children.begin == 1u32 {
        leaf = syntax_child(syntax, leaf, 0u32)
    }
    if !leaf.kind.is(NodeKind.Name) { return none }
    let token = syntax.tokens[leaf.tokens.begin as usize]
    if !token.kind.is(Kind.Word) { return none }
    if leaf.tokens.end as usize >= syntax.tokens.len() { return none }
    let bang = syntax.tokens[leaf.tokens.end as usize]
    if !bang.kind.is(Kind.Symbol) || bang.span.begin != token.span.end ||
        bang.span.end != bang.span.begin + 1u32 || bytes[bang.span.begin as usize] != b'!' { return none }
    token.identifier(bytes)
}

fn local_macro(read source: SourceFile, read scope: SourceModule, invocation: SyntaxNode, read spelling: List<u8>): bool {
    let bytes = source.bytes.as_slice()
    let syntax = read source.syntax
    for item in scope.items.as_slice() {
        let node = syntax.nodes[item.id.index as usize]
        if !node.kind.is(NodeKind.MacroDefinition) { continue }
        if let present(name) = macro_name_at(bytes, syntax, node), name == spelling { return true }
    }
    for node in syntax.nodes.as_slice() {
        if !node.kind.is(NodeKind.MacroDefinition) || node.span.end > invocation.span.begin { continue }
        if let present(name) = macro_name_at(bytes, syntax, node), name == spelling {
            var enclosing: SyntaxNode? = none
            for block in syntax.nodes.as_slice() {
                if !block.kind.is(NodeKind.Block) || block.span.begin > node.span.begin || block.span.end < node.span.end { continue }
                if let present(previous) = enclosing, previous.span.end - previous.span.begin <= block.span.end - block.span.begin { continue }
                enclosing = present(block)
            }
            if let present(block) = enclosing, block.span.begin <= invocation.span.begin && block.span.end >= invocation.span.end { return true }
        }
    }
    false
}

fn macro_name_at(read bytes: [u8], read syntax: Parsed, definition: SyntaxNode): List<u8>? {
    let count = definition.children.end - definition.children.begin
    if count < 2u32 { return none }
    let identifier = syntax_child(syntax, definition, count - 2u32)
    if !identifier.kind.is(NodeKind.Name) { return none }
    let token = syntax.tokens[identifier.tokens.begin as usize]
    token.identifier(bytes)
}

fn significant_token(read tokens: [Token], begin: usize, end: usize): usize? {
    for index in begin..end {
        let token = tokens[index]
        if !token.kind.is(Kind.Space) && !token.kind.is(Kind.Comment) && !token.kind.is(Kind.Newline) { return present(index) }
    }
    none
}

fn delimiter(read bytes: [u8], read tokens: [Token], index: usize): u8 {
    if index >= tokens.len() { return 0u8 }
    let token = tokens[index]
    if !token.kind.is(Kind.Symbol) || token.span.end != token.span.begin + 1u32 { return 0u8 }
    bytes[token.span.begin as usize]
}

fn matching_delimiter(read bytes: [u8], read tokens: [Token], begin: usize, end: usize): usize? {
    let opening = delimiter(bytes, tokens, begin)
    let closing = if opening == b'(' { b')' } else if opening == b'[' { b']' } else if opening == b'{' { b'}' } else { return none }
    var stack = List<u8>()
    stack.push(closing)
    for index in (begin + 1usize)..end {
        let byte = delimiter(bytes, tokens, index)
        if byte == b'(' { stack.push(b')') }
        else if byte == b'[' { stack.push(b']') }
        else if byte == b'{' { stack.push(b'}') }
        else if byte == b')' || byte == b']' || byte == b'}' {
            if stack.pop().or_panic() != byte { return none }
            if stack.is_empty() { return present(index) }
        }
    }
    none
}

fn tool_index(read macros: List<HostTool>, read name: Text): usize? {
    for index in 0usize..macros.len() {
        if macros[index].name.as_text() == name { return present(index) }
    }
    none
}

fn macro_response(read loaded: PackageSources, index: usize, site: Span, read spelling: Text,
    read tokens: List<MacroToken>, read macros: List<HostTool>, read profile: Text): String? throws io.Error {
    let present(selected) = tool_index(macros, spelling) else { return none }
    let tool = read macros[selected]
    let request = encode_macro_request(spelling, tokens.as_slice())
    let output = match take capture run_tool(tool, profile, true, request.as_bytes()) {
        success(value) => match take value {
            success(output) => take output,
            failure(message) => {
                let _ = try report_module_error(loaded, index, CheckError(CheckPhase.Macro, site, "procedural macro failed"),
                    format(f"procedural macro '{spelling}!' failed: {message.as_text()}").as_text())
                return none
            }
        },
        failure(error) => {
            let _ = try report_module_error(loaded, index, CheckError(CheckPhase.Macro, site, "procedural macro failed"),
                format(f"procedural macro '{spelling}!' failed: {error.message()}").as_text())
            return none
        }
    }
    let response = match take parse_macro_response(String.from_utf8_lossy(output.as_slice()).as_text()) {
        success(value) => value,
        failure(message) => {
            let _ = try report_module_error(loaded, index, CheckError(CheckPhase.Macro, site, "procedural macro failed"),
                format(f"procedural macro '{spelling}!' failed: {message.as_text()}").as_text())
            return none
        }
    }
    if !response.errors.is_empty() {
        for message in response.errors.as_slice() {
            let _ = try report_module_error(loaded, index, CheckError(CheckPhase.Macro, site, "procedural macro failed"),
                format(f"procedural macro '{spelling}!': {message.as_text()}").as_text())
        }
        return none
    }
    let syntax = tokenize(response.text.as_bytes(), site.source)
    if syntax.diagnostics.error_count != 0usize {
        let _ = try report_module_error(loaded, index, CheckError(CheckPhase.Macro, site, "procedural macro produced text that does not lex"),
            format(f"procedural macro '{spelling}!' produced text that does not lex").as_text())
        return none
    }
    present(take response.text)
}

fn token_arguments(read loaded: PackageSources, index: usize, site: Span, read macros: List<HostTool>,
    read profile: Text, read bytes: [u8], read syntax: [Token], begin: usize, end: usize, depth: usize): List<MacroToken>? throws io.Error {
    var tokens = List<MacroToken>()
    var spaced = false
    var previous: usize? = none
    var position = begin
    while position < end {
        let token = syntax[position]
        if token.kind.is(Kind.Space) { spaced = true; position += 1usize; continue }
        if token.kind.is(Kind.Comment) {
            spaced = true
            let comment = read bytes[token.span.begin as usize..token.span.end as usize]
            var offset = 0usize
            while offset < comment.len() {
                let byte = comment[offset]
                if byte == b'\r' || byte == b'\n' {
                    tokens.push(MacroToken(from_text("newline"), from_text("\n"), false))
                    if byte == b'\r' && offset + 1usize < comment.len() && comment[offset + 1usize] == b'\n' {
                        offset += 1usize
                    }
                }
                offset += 1usize
            }
            position += 1usize
            continue
        }
        var nested: (usize, usize)? = none
        if token.kind.is(Kind.Word) && position + 2usize < end &&
            delimiter(bytes, syntax, position + 1usize) == b'!' &&
            syntax[position + 1usize].span.begin == token.span.end {
            var qualified = false
            if let present(prior) = previous {
                qualified = delimiter(bytes, syntax, prior) == b'.' || delimiter(bytes, syntax, prior) == b':'
            }
            if let present(opening) = significant_token(syntax, position + 2usize, end), !qualified,
                let present(closing) = matching_delimiter(bytes, syntax, opening, end) {
                nested = present((opening, closing))
            }
        }
        if let present((opening, closing)) = nested {
            if let present(name) = token.identifier(bytes), tool_index(macros, String.from_utf8_lossy(name.as_slice()).as_text()).is_present() {
                let spelling = String.from_utf8_lossy(name.as_slice())
                if depth >= 256usize {
                    let _ = try report_module_error(loaded, index, CheckError(CheckPhase.Macro, site, "macro recursion limit of 256 exceeded"))
                    return none
                }
                let present(arguments) = try token_arguments(loaded, index, site, macros, profile, bytes, syntax,
                    opening + 1usize, closing, depth + 1usize) else { return none }
                let present(text) = try macro_response(loaded, index, site, spelling.as_text(), arguments, macros, profile) else { return none }
                let lexed = tokenize(text.as_bytes(), site.source)
                let present(expanded) = try token_arguments(loaded, index, site, macros, profile, text.as_bytes(), lexed.tokens.as_slice(),
                    0usize, lexed.tokens.len() - 1usize, depth + 1usize) else { return none }
                var first = true
                for item in take expanded {
                    if first { tokens.push(MacroToken(take item.kind, take item.text, spaced || item.spaced)) }
                    else { tokens.push(take item) }
                    spaced = false
                    first = false
                }
                position = closing + 1usize
                previous = present(position - 1usize)
                continue
            }
        }
        let text = if token.kind.is(Kind.Newline) { from_text("\n") }
            else { String.from_utf8_lossy(bytes[token.span.begin as usize..token.span.end as usize]) }
        tokens.push(MacroToken(from_text(macro_kind(token.kind)), take text, spaced))
        spaced = false
        previous = present(position)
        position += 1usize
    }
    present(take tokens)
}

fn macro_arguments(read loaded: PackageSources, index: usize, read macros: List<HostTool>, read profile: Text,
    read bytes: [u8], read syntax: Parsed, invocation: SyntaxNode): List<MacroToken>? throws io.Error {
    let count = invocation.children.end - invocation.children.begin
    let tree = syntax_child(syntax, invocation, count - 1u32)
    if tree.tokens.end <= tree.tokens.begin + 1u32 { return present(List<MacroToken>()) }
    try token_arguments(loaded, index, invocation.span, macros, profile, bytes, syntax.tokens.as_slice(),
        (tree.tokens.begin + 1u32) as usize, (tree.tokens.end - 1u32) as usize, 0usize)
}

fn active_invocations(read source: SourceFile, read scope: SourceModule): List<SyntaxNode> {
    var pending = List<usize>()
    for item in scope.items.as_slice() { pending.push(item.id.index as usize) }
    var invocations = List<SyntaxNode>()
    while let present(index) = pending.pop() {
        let node = source.syntax.nodes[index]
        if node.kind.is(NodeKind.MacroDefinition) || node.kind.is(NodeKind.ModuleDeclaration) { continue }
        if node.kind.is(NodeKind.MacroInvocation) {
            invocations.push(node)
            continue
        }
        var child = node.children.end
        while child > node.children.begin {
            child -= 1u32
            pending.push(source.syntax.children[child as usize].index as usize)
        }
    }
    invocations
}

fn procedural_edits(read loaded: PackageSources, read macros: List<HostTool>, read profile: Text): List<List<Edit>>? throws io.Error {
    var edits = List<List<Edit>>()
    for _ in 0usize..loaded.sources.len() { edits.push(List<Edit>()) }
    for index in 0usize..loaded.sources.len() {
        let scope = read loaded.sources[index]
        let source = source_file(loaded.sources, index)
        var invocations = active_invocations(source, scope)
        invocations.sort_by_key(fn(read node: SyntaxNode): u32 { node.span.begin })
        var end = 0u32
        for invocation in invocations.as_slice() {
            if invocation.span.begin < end { continue }
            let present(name) = macro_name(source.bytes.as_slice(), source.syntax, invocation) else { continue }
            if local_macro(source, scope, invocation, name) { continue }
            let spelling = String.from_utf8_lossy(name.as_slice())
            if tool_index(macros, spelling.as_text()).is_none() { continue }
            let present(tokens) = try macro_arguments(loaded, index, macros, profile, source.bytes.as_slice(), source.syntax, invocation) else { return none }
            let present(response) = try macro_response(loaded, index, invocation.span, spelling.as_text(), tokens, macros, profile) else { return none }
            var text = if invocation.operation.is_present() && !response.is_empty() { from_text("(") } else { from_text("") }
            text.push_str(response.as_text())
            if invocation.operation.is_present() && !response.is_empty() { text.push(')') }
            var mappings = List<GeneratedText>()
            if !text.is_empty() { mappings.push(GeneratedText(0usize, text.as_bytes().len(), invocation.span)) }
            edits[scope.file].push(generated_edit(invocation.span, text.as_bytes().to_vec(), mappings))
            end = invocation.span.end
        }
    }
    present(take edits)
}

pub parent fn load_graph(read graph: PackageGraph, read library_dir: path.Path, debug_assertions: bool,
    harness_build: bool = false, quiet: bool = false, target: Target = hosted_target()): PackageSources? throws io.Error {
    let host_tools = plan_host_tools(graph, target.triple)
    let profile = if debug_assertions { "debug" } else { "release" }
    var host_results = empty_results(graph)
    if !try run_scripts(graph, host_tools, library_dir, debug_assertions, mut host_results) { return none }
    for tool in host_tools.macros.as_slice() {
        if !try build_host_tool(graph, tool, library_dir, debug_assertions, host_results, true) { return none }
    }
    var feature_sets = List<List<String>>()
    for package in graph.packages.as_slice() { feature_sets.push(package.features.clone()) }
    for index in 0usize..host_results.len() {
        if let present(result) = host_results[index].as_view() { feature_sets[index] = result.features.clone() }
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
                if !quiet { io.eprint("nylon: error[internal]: selected target package has no source entry [N2488]\n") }
                return none
            }
        }
        if seen.insert(source.to_path_buf(), ()).is_present() {
            if !quiet { io.eprint("error[name]: source file has more than one module identity [N2513]\n") }
            return none
        }
        let index = sources.len()
        let features = if let present(result) = host_results[package_index].as_view() { read result.features } else { read package.features }
        let present((module_source, expansion)) = try load_module(source, index, package_index, none, features, debug_assertions, no_overrides, quiet, target) else { return none }
        paths.push(ModulePath(source.to_path_buf(), source.parent().or_panic().to_path_buf(), take expansion))
        sources.push(take module_source)
        source_indices.push(present(index))
    }
    var loaded = PackageSources(take sources, take paths, package_mounts(graph, source_indices),
        Map<List<u8>, usize>(), !graph.packages[0usize].is_library, List<u32>(), List<String>(), List<List<String>>(), List<String>())
    for index in 0usize..host_results.len() {
        let present(result) = host_results[index].as_view() else { continue }
        if graph.packages[index].is_host { continue }
        for library in result.libraries.as_slice() {
            if !has_name(loaded.link_libraries, library.as_text()) { loaded.link_libraries.push(from_text(library.as_text())) }
        }
        for generated in result.modules.as_slice() {
            if let present(root) = source_indices[index] {
                let spelling = mount_name(generated.name.as_text())
                if loaded.mounts[0usize].contains_key(spelling) || loaded.mounts[index].contains_key(spelling) ||
                    shadows_library(loaded.sources, 0usize, spelling) || shadows_library(loaded.sources, root, spelling) {
                    script_error(host_tools.scripts, index, format(f"module '{generated.name.as_text()}' collides with another root module").as_text())
                    return none
                }
                let source_index = loaded.sources.len()
                let present((module_source, expansion)) = try load_module(generated.source.as_path(), source_index, index, none,
                    result.features, debug_assertions, no_overrides, quiet, target) else { return none }
                if seen.insert(generated.source.to_path_buf(), ()).is_present() {
                    script_error(host_tools.scripts, index, format(f"module '{generated.name.as_text()}' collides with another root module").as_text())
                    return none
                }
                let _ = loaded.mounts[0usize].insert(spelling.as_slice().to_vec(), source_index + 0usize)
                if index != 0usize { let _ = loaded.mounts[index].insert(take spelling, source_index) }
                loaded.paths.push(ModulePath(generated.source.to_path_buf(), generated.source.parent().or_panic().to_path_buf(), take expansion))
                loaded.sources.push(take module_source)
            }
        }
    }
    if !try discover_modules(mut loaded, mut seen, graph.packages.as_slice(), List<String>(),
        library_dir, debug_assertions, harness_build, no_overrides, quiet, host_tools.macros, profile, feature_sets, target) { return none }
    present(take loaded)
}

fn root_module_collision(read loaded: PackageSources, owner: usize, read packages: [ResolvedPackage], read spelling: List<u8>): bool {
    if loaded.sources[owner].parent.is_present() { return false }
    if owner != 0usize {
        let package = loaded.sources[owner].package_index
        if package >= packages.len() { return false }
        let name = mount_name(packages[package].name.as_text())
        let present(root) = loaded.mounts[package].get(name) else { return false }
        if *root != owner { return false }
    }
    loaded.mounts[loaded.sources[owner].package_index].contains_key(spelling)
}

fn discover_modules(mut loaded: PackageSources, mut seen: Map<path.PathBuf, Unit>,
    read packages: [ResolvedPackage], read standalone_features: List<String>,
    read library_dir: path.Path, debug_assertions: bool, harness_build: bool,
    read overrides: Map<path.PathBuf, List<u8>>, quiet: bool = false,
    read macros: List<HostTool> = List<HostTool>(), read profile: Text = "debug",
    read feature_sets: List<List<String>> = List<List<String>>(), target: Target = hosted_target()): bool throws io.Error {
    let first_library = loaded.mounts.len()
    let mount_libraries = !library_dir.as_os_str().is_empty()
    if mount_libraries {
        for _ in 0usize..(LibraryRoot.Std as usize + 1usize) { loaded.mounts.push(Map<List<u8>, usize>()) }
    }
    let no_features = List<String>()
    var owner = 0usize
    while owner < loaded.sources.len() {
        let package_index = loaded.sources[owner].package_index
        let features = if package_index < feature_sets.len() { read feature_sets[package_index] }
            else if package_index < packages.len() { read packages[package_index].features }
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
                if root_module_collision(loaded, owner, packages, declaration.name) {
                    if !quiet {
                        let _ = try report_module_error(loaded, owner,
                            CheckError(CheckPhase.Name, declaration.span, "module collides with a dependency package or generated root module"))
                    }
                    return false
                }
                let file = loaded.sources[owner].file
                let source = source_file(loaded.sources, owner)
                let items = match take capture active_items(source.bytes.as_slice(), source.syntax, features, debug_assertions, present(body), target) {
                    success(items) => take items,
                    failure(error) => {
                        if !quiet { let _ = try report_module_error(loaded, owner, error) }
                        return false
                    }
                }
                let _ = loaded.sources[owner].modules.insert(take declaration.name, ModuleLink(index, declaration.visibility))
                loaded.paths.push(ModulePath(path.PathBuf.new(), take directory, MacroSource(List<u8>(), List<Origin>())))
                loaded.sources.push(SourceModule(none, file, Map<List<u8>, ModuleLink>(), package_index, present(owner), take items, target.ordinal()))
                continue
            }
            var filename = declaration.name.as_slice().to_vec()
            filename.extend_from_slice(b".ny")
            let flat = loaded.paths[owner].children.join(path.path_buf_from_bytes(filename.as_slice()))
            let nested = directory.join("module.ny")
            if root_module_collision(loaded, owner, packages, declaration.name) {
                if !quiet {
                    let _ = try report_module_error(loaded, owner,
                        CheckError(CheckPhase.Name, declaration.span, "module collides with a dependency package or generated root module"))
                }
                return false
            }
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
            let present((module_source, expansion)) = try load_module(source.as_path(), index, package_index, present(owner), features, debug_assertions, overrides, quiet, target) else { return false }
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
            let target_features = if target_pkg < feature_sets.len() { read feature_sets[target_pkg] }
            else if target_pkg < packages.len() { read packages[target_pkg].features }
                else if packages.is_empty() && target_pkg == 0usize { read standalone_features }
                else { read no_features }
            let present((module_source, expansion)) = try load_module(source.as_path(), index, target_pkg, present(target_owner), target_features, debug_assertions, overrides, quiet, target) else { return false }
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
                let present((module_source, expansion)) = try load_module(canonical.as_path(), index, library_package, none, no_features, debug_assertions, overrides, quiet, target) else { return false }
                let _ = loaded.libraries.insert(take spelling, index)
                loaded.paths.push(ModulePath(take canonical, take directory, take expansion))
                loaded.sources.push(take module_source)
            }
        }
        owner += 1usize
    }
    try expand_loaded(mut loaded, packages, standalone_features, debug_assertions, harness_build, quiet, macros, profile, feature_sets, target)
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
    read standalone_features: List<String>, debug_assertions: bool, harness_build: bool, quiet: bool = false,
    read macros: List<HostTool> = List<HostTool>(), read profile: Text = "debug",
    read package_feature_sets: List<List<String>> = List<List<String>>(), target: Target = hosted_target()): bool throws io.Error {
    var feature_sets = List<List<String>>()
    if packages.is_empty() {
        feature_sets.push(standalone_features.clone())
    } else {
        if !package_feature_sets.is_empty() { feature_sets = package_feature_sets.clone() }
        else { for package in packages { feature_sets.push(package.features.clone()) } }
    }
    loaded.package_features = feature_sets.clone()
    if !feature_sets.is_empty() { loaded.root_features = feature_sets[0usize].clone() }
    let no_features = List<String>()
    var converged = false
    var last_changed = 0usize
    for _pass in 0usize..257usize {
        if !macros.is_empty() {
            let present(procedural) = try procedural_edits(loaded, macros, profile) else { return false }
            var available = take procedural
            var changed_procedural = false
            for index in 0usize..available.len() {
                if available[index].is_empty() { continue }
                changed_procedural = true
                last_changed = index
                let source = source_file(loaded.sources, index)
                let changes = core.mem.replace(mut available[index], List<Edit>())
                let expansion = match take capture apply(source.bytes.as_slice(), take changes) {
                    success(value) => value.or_panic(),
                    failure(error) => {
                        if !quiet { let _ = try report_module_error(loaded, index, CheckError(CheckPhase.Macro, error.span, error.fault.message())) }
                        return false
                    }
                }
                let syntax = parse_expanded(expansion.bytes.as_slice(), index as u32, expansion.assemblies.as_slice())
                if syntax.diagnostics.error_count != 0usize {
                    if !quiet {
                        let _ = try report_source(loaded.paths[index].source.as_path(), source.bytes.as_slice(),
                            syntax.diagnostics, expansion.origins.as_slice())
                    }
                    return false
                }
                let package_index = loaded.sources[index].package_index
                let features = if package_index < feature_sets.len() { read feature_sets[package_index] } else { read no_features }
                let items = match take capture active_items(expansion.bytes.as_slice(), syntax, features, debug_assertions, none, target) {
                    success(items) => take items,
                    failure(error) => {
                        if !quiet { let _ = try report_module_error(loaded, index, error) }
                        return false
                    }
                }
                let previous_bytes = {
                    let current_source = mut loaded.sources[index]
                    current_source.items = take items
                    let previous = core.mem.replace(mut current_source.content,
                        present(SourceFile(take expansion.bytes, take syntax, List<(u32, usize)>()))).or_panic()
                    take previous.bytes
                }
                if loaded.paths[index].expansion.origins.is_empty() {
                    loaded.paths[index].expansion = MacroSource(take previous_bytes, take expansion.origins)
                } else {
                    let composed = compose_origins(loaded.paths[index].expansion.origins.as_slice(), expansion.origins.as_slice())
                    loaded.paths[index].expansion.origins = take composed
                }
                if let failure(error) = capture refresh_inline_items(mut loaded.sources, index, features, debug_assertions) {
                    if !quiet { let _ = try report_module_error(loaded, index, error) }
                    return false
                }
            }
            if changed_procedural { continue }
        }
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
            let items = match take capture active_items(expansion.bytes.as_slice(), syntax, features, debug_assertions, none, target) {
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
    debug_assertions: bool, harness_build: bool = false, quiet: bool = false,
    target: Target = hosted_target()): PackageSources? throws io.Error {
    let no_overrides = Map<path.PathBuf, List<u8>>()
    let present((module_source, expansion)) = try load_module(source, 0, 0, none, features, debug_assertions, no_overrides, quiet, target) else { return none }
    let canonical = try fs.canonicalize(source)
    try load_standalone_modules_with_overrides(take canonical, take module_source, take expansion, features, library_dir,
        debug_assertions, no_overrides, harness_build, quiet, target)
}

pub parent fn load_standalone_modules(take canonical: path.PathBuf, take module_source: SourceModule, take expansion: MacroSource,
    read features: List<String>, read library_dir: path.Path, debug_assertions: bool,
    harness_build: bool = false, quiet: bool = false, target: Target = hosted_target()): PackageSources? throws io.Error {
    let no_overrides = Map<path.PathBuf, List<u8>>()
    try load_standalone_modules_with_overrides(take canonical, take module_source, take expansion, features, library_dir,
        debug_assertions, no_overrides, harness_build, quiet, target)
}

pub parent fn load_standalone_modules_with_overrides(take canonical: path.PathBuf, take module_source: SourceModule, take expansion: MacroSource,
    read features: List<String>, read library_dir: path.Path, debug_assertions: bool,
    read overrides: Map<path.PathBuf, List<u8>>, harness_build: bool = false, quiet: bool = false,
    target: Target = hosted_target()): PackageSources? throws io.Error {
    var selected = take module_source
    selected.target = target.ordinal()
    var sources = List<SourceModule>()
    sources.push(take selected)
    var paths = List<ModulePath>()
    let children = canonical.parent().or_panic().to_path_buf()
    var seen = Map<path.PathBuf, Unit>()
    let _ = seen.insert(canonical.to_path_buf(), ())
    paths.push(ModulePath(take canonical, take children, take expansion))
    var mounts = List<Map<List<u8>, usize>>()
    mounts.push(Map<List<u8>, usize>())
    var loaded = PackageSources(take sources, take paths, take mounts, Map<List<u8>, usize>(), true,
        List<u32>(), List<String>(), List<List<String>>(), List<String>())
    if !try discover_modules(mut loaded, mut seen, List<ResolvedPackage>().as_slice(), features, library_dir,
        debug_assertions, harness_build, overrides, quiet, List<HostTool>(), "debug", List<List<String>>(), target) { return none }
    present(take loaded)
}
