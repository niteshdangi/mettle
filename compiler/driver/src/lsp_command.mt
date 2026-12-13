import std.{ env, fs, io, path }
import std.ffi.os_str_from_text
import std.io.{ BufRead, Reader, Writer }
import alloc.vec.List
import alloc.hash_map.Map
import alloc.string.{ String, from_text }
import core.text.Text
import std.macros.format
import mettle_editor.{ LSP_HEADER_BYTES, LineIndex, LspDiagnostic, LspFrame, LspSession, frame_lsp_message, line_index, lsp_diagnostics, lsp_frame_extent, lsp_session, path_from_uri, uri_from_path }
import mettle_syntax.parse
import mettle_syntax.macros.Origin
import mettle_foundation.Span
import mettle_pipeline.{ CompileError, LoweringError, ModuleLink, SourceFile, SourceModule, active_items, check_modules, source_file }
import super.{ METTLE_VERSION, MacroSource, check_phase_name, phase_name, supported_target }

import super.sources.{ PackageSources, load_standalone_modules_with_overrides }

type DocumentDiagnostics {
    uri: List<u8>
    bytes: List<u8>
    items: List<LspDiagnostic>
}

fn push_lsp_issue_local(mut diagnostics: List<LspDiagnostic>, read bytes: [u8], span: Span,
    read phase: Text from static, read message: Text): Unit {
    var begin = span.begin as usize
    if begin > bytes.len() { begin = bytes.len() }
    var end = span.end as usize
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

fn push_lsp_issue(mut diagnostics: List<LspDiagnostic>, read bytes: [u8], span: Span,
    read phase: Text from static, read message: Text): Unit {
    let local_span = if span.source == 0u32 { span } else { Span(0u32, 0u32, 0u32) }
    push_lsp_issue_local(mut diagnostics, bytes, local_span, phase, message)
}

fn push_loaded_lsp_issue(mut root_diagnostics: List<LspDiagnostic>, mut extra: List<DocumentDiagnostics>,
    read loaded: PackageSources, read root_bytes: [u8], span: Span, read phase: Text from static, read message: Text): Unit {
    if span.source == 0u32 {
        push_lsp_issue_local(mut root_diagnostics, root_bytes, span, phase, message)
        return
    }
    let idx = span.source as usize
    if idx < loaded.sources.len() && idx < loaded.paths.len() {
        let child_bytes = source_file(loaded.sources, idx).bytes.as_slice()
        let child_uri = uri_from_path(loaded.paths[idx].source.as_os_str().as_bytes())
        var child_diags = List<LspDiagnostic>()
        push_lsp_issue_local(mut child_diags, child_bytes, span, phase, message)
        extra.push(DocumentDiagnostics(take child_uri, child_bytes.to_vec(), take child_diags))
        return
    }
    push_lsp_issue(mut root_diagnostics, root_bytes, span, phase, message)
}

fn open_document_overrides(read session: LspSession): Map<path.PathBuf, List<u8>> throws io.Error {
    var overrides = Map<path.PathBuf, List<u8>>()
    let uris = session.open_document_uris()
    for open_uri in uris.as_slice() {
        if let present(doc) = session.document(open_uri.as_slice()) {
            let raw_path = path_from_uri(open_uri.as_slice())
            let source = path.path_buf_from_bytes(raw_path.as_slice())
            let canonical = match take capture fs.canonicalize(source) {
                success(absolute) => take absolute,
                failure(error) => {
                    if !error.kind().is(io.ErrorKind.NotFound) { throw error }
                    if source.is_absolute() { source.to_path_buf() } else { (try env.current_dir()).join(source) }
                }
            }
            let _ = overrides.insert(take canonical, doc.contents().to_vec())
        }
    }
    overrides
}

fn lsp_document_diagnostics(read uri: [u8], read bytes: [u8], read library_dir: path.Path,
    read overrides: Map<path.PathBuf, List<u8>>): (List<LspDiagnostic>, List<DocumentDiagnostics>, List<List<u8>>, bool) throws io.Error {
    var diagnostics = List<LspDiagnostic>()
    var extra = List<DocumentDiagnostics>()
    var dep_uris = List<List<u8>>()
    let parsed = parse(bytes, 0u32)
    if parsed.diagnostics.error_count != 0usize {
        for issue in parsed.diagnostics.issues.as_slice() {
            push_lsp_issue(mut diagnostics, bytes, issue.span, phase_name(issue.phase), issue.message)
        }
        return (take diagnostics, take extra, take dep_uris, false)
    }
    let features = List<String>()
    let items = match take capture active_items(bytes, parsed, features, true) {
        success(items) => take items,
        failure(error) => {
            push_lsp_issue(mut diagnostics, bytes, error.span, check_phase_name(error.phase), error.message)
            return (take diagnostics, take extra, take dep_uris, false)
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
    let present(loaded) = take try load_standalone_modules_with_overrides(take canonical, take module_source, take expansion,
        features, library_dir, true, overrides, false, true) else {
        push_lsp_issue(mut diagnostics, bytes, Span(0u32, 0u32, 0u32), "name", "could not load the document's module graph")
        return (take diagnostics, take extra, take dep_uris, false)
    }
    for pi in 1usize..loaded.paths.len() {
        let p = loaded.paths[pi].source.as_os_str().as_bytes()
        if !p.is_empty() { dep_uris.push(uri_from_path(p)) }
    }
    match capture check_modules(loaded.sources, loaded.mounts, false, loaded.libraries) {
        failure(CompileError.Check(error)) => {
            push_loaded_lsp_issue(mut diagnostics, mut extra, loaded, bytes, error.span, check_phase_name(error.phase), error.message)
        },
        failure(CompileError.Lower(LoweringError.Unsupported(span))) => {
            push_loaded_lsp_issue(mut diagnostics, mut extra, loaded, bytes, span, "feature", "native lowering does not support this construct yet")
        },
        failure(CompileError.Lower(LoweringError.Uninitialized(span))) => {
            push_loaded_lsp_issue(mut diagnostics, mut extra, loaded, bytes, span, "ownership", "use of possibly uninitialized binding")
        },
        failure(CompileError.Lower(LoweringError.Borrow(span, _))) => {
            push_loaded_lsp_issue(mut diagnostics, mut extra, loaded, bytes, span, "ownership", "borrow violation")
        },
        failure(CompileError.Lower(LoweringError.BorrowGap(span))) => {
            push_loaded_lsp_issue(mut diagnostics, mut extra, loaded, bytes, span, "feature", "native borrow checking does not support this construct yet")
        },
        failure(CompileError.Lower(_)) => {
            push_lsp_issue(mut diagnostics, bytes, Span(0u32, 0u32, 0u32), "internal", "native lowering verification failed")
        },
        success(_) => ()
    }
    (take diagnostics, take extra, take dep_uris, true)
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

pub parent fn run_lsp(read args: env.ArgsOs): i32 throws io.Error {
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
    var published_deps = Map<List<u8>, List<List<u8>>>()
    var graph_deps = Map<List<u8>, List<List<u8>>>()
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
        let update = session.receive(body, METTLE_VERSION.as_bytes())
        if let present(reply) = take update.reply {
            let framed = frame_lsp_message(reply.as_slice())
            try output.write_all(framed.as_slice())
            try output.flush()
        }
        if let present(changed) = take update.changed_uri {
            let overrides = try open_document_overrides(session)
            var to_check = List<List<u8>>()
            to_check.push(changed.as_slice().to_vec())
            for root_key in graph_deps.keys() {
                if root_key.as_slice() == changed.as_slice() { continue }
                if session.document(root_key.as_slice()).is_none() { continue }
                if let present(deps) = graph_deps.get(root_key) {
                    for dep in deps.as_slice() {
                        if dep.as_slice() == changed.as_slice() {
                            to_check.push(root_key.as_slice().to_vec())
                            break
                        }
                    }
                }
            }
            for target_uri in to_check.as_slice() {
                let prev_deps = match take published_deps.remove(target_uri.as_slice().to_vec()) {
                    present(list) => take list,
                    none => List<List<u8>>()
                }
                let prev_graph_deps = match take graph_deps.remove(target_uri.as_slice().to_vec()) {
                    present(list) => take list,
                    none => List<List<u8>>()
                }
                var new_deps = List<List<u8>>()
                if let present(document) = session.document(target_uri.as_slice()) {
                    let bytes = document.contents()
                    let (diagnostics, extra, deps, graph_loaded) = match take capture lsp_document_diagnostics(target_uri.as_slice(), bytes, library_dir, overrides) {
                        success(result) => take result,
                        failure(error) => {
                            var diagnostics = List<LspDiagnostic>()
                            let reason = error.message()
                            push_lsp_issue(mut diagnostics, bytes, Span(0u32, 0u32, 0u32), "io", reason.as_text())
                            (take diagnostics, List<DocumentDiagnostics>(), List<List<u8>>(), false)
                        }
                    }
                    if graph_loaded {
                        if !deps.is_empty() {
                            let _ = graph_deps.insert(target_uri.as_slice().to_vec(), take deps)
                        }
                    } else if !prev_graph_deps.is_empty() {
                        let _ = graph_deps.insert(target_uri.as_slice().to_vec(), take prev_graph_deps)
                    }
                    let reply = lsp_diagnostics(target_uri.as_slice(), document, diagnostics.as_slice())
                    let framed = frame_lsp_message(reply.as_slice())
                    try output.write_all(framed.as_slice())
                    for doc in extra.as_slice() {
                        if session.document(doc.uri.as_slice()).is_present() { continue }
                        let child_lines = line_index(doc.bytes.as_slice().to_vec())
                        let child_reply = lsp_diagnostics(doc.uri.as_slice(), child_lines, doc.items.as_slice())
                        let child_framed = frame_lsp_message(child_reply.as_slice())
                        try output.write_all(child_framed.as_slice())
                        new_deps.push(doc.uri.as_slice().to_vec())
                    }
                }
                if !new_deps.is_empty() {
                    let _ = published_deps.insert(target_uri.as_slice().to_vec(), take new_deps)
                }
                let empty_lines = line_index(List<u8>())
                let empty_items = List<LspDiagnostic>()
                for old_uri in prev_deps.as_slice() {
                    if session.document(old_uri.as_slice()).is_present() { continue }
                    var still_active = false
                    for root_key in published_deps.keys() {
                        if let present(dep_list) = published_deps.get(root_key) {
                            for dep in dep_list.as_slice() {
                                if dep.as_slice() == old_uri.as_slice() {
                                    still_active = true
                                    break
                                }
                            }
                        }
                        if still_active { break }
                    }
                    if !still_active {
                        let clear_reply = lsp_diagnostics(old_uri.as_slice(), empty_lines, empty_items.as_slice())
                        let clear_framed = frame_lsp_message(clear_reply.as_slice())
                        try output.write_all(clear_framed.as_slice())
                    }
                }
            }
            try output.flush()
        }
    }
    session.exit_status()
}
