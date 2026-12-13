import std.{ env, fs, io, path }
import std.ffi.os_str_from_text
import std.io.{ BufRead, Reader, Writer }
import alloc.vec.List
import alloc.hash_map.Map
import alloc.string.{ String, from_text }
import core.text.Text
import std.macros.format
import mettle_editor.{ LSP_HEADER_BYTES, LineIndex, LspDiagnostic, LspFrame, LspSession, frame_lsp_message, fs_path_from_uri, line_index, lsp_diagnostics, lsp_frame_extent, lsp_session, uri_from_path }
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

fn canonical_path_for_uri(read uri: [u8]): (path.PathBuf, bool) throws io.Error {
    let raw_path = fs_path_from_uri(uri)
    let source = path.path_buf_from_bytes(raw_path.as_slice())
    match take capture fs.canonicalize(source) {
        success(absolute) => (take absolute, true),
        failure(error) => {
            if !error.kind().is(io.ErrorKind.NotFound) { throw error }
            let fallback = if source.is_absolute() { source.to_path_buf() } else { (try env.current_dir()).join(source) }
            (take fallback, false)
        }
    }
}

fn canonical_uri_for(read uri: [u8]): List<u8> throws io.Error {
    let (canonical, _) = try canonical_path_for_uri(uri)
    uri_from_path(canonical.as_os_str().as_bytes())
}

fn static_phase_name(read phase: Text): read Text from static {
    let b = phase.as_bytes()
    if b == b"lex" { "lex" }
    else if b == b"parse" { "parse" }
    else if b == b"feature" { "feature" }
    else if b == b"limit" { "limit" }
    else if b == b"name" { "name" }
    else if b == b"type" { "type" }
    else if b == b"signature" { "signature" }
    else if b == b"attribute" { "attribute" }
    else if b == b"macro" { "macro" }
    else if b == b"effects" { "effects" }
    else if b == b"region" { "region" }
    else if b == b"constant" { "constant" }
    else if b == b"unsafe" { "unsafe" }
    else if b == b"ownership" { "ownership" }
    else if b == b"assembly" { "assembly" }
    else { "internal" }
}

fn clone_lsp_diagnostic(read d: LspDiagnostic): LspDiagnostic {
    LspDiagnostic(d.begin, d.end, d.severity, static_phase_name(d.phase), d.message.as_slice().to_vec())
}

fn push_unique_diagnostic(mut out: List<LspDiagnostic>, read d: LspDiagnostic): Unit {
    for existing in out.as_slice() {
        if existing.begin == d.begin && existing.end == d.end && existing.severity == d.severity &&
            existing.phase.as_bytes() == d.phase.as_bytes() &&
            existing.message.as_slice() == d.message.as_slice() {
            return
        }
    }
    out.push(clone_lsp_diagnostic(d))
}

fn push_unique_uri(mut list: List<List<u8>>, read uri: [u8]): Unit {
    for existing in list.as_slice() {
        if existing.as_slice() == uri { return }
    }
    list.push(uri.to_vec())
}

fn lsp_document_diagnostics(read canonical_path: path.Path, read bytes: [u8], read library_dir: path.Path,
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
    let canonical = canonical_path.to_path_buf()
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
    var own_diagnostics = Map<List<u8>, List<LspDiagnostic>>()
    var root_extra = Map<List<u8>, List<DocumentDiagnostics>>()
    var graph_deps = Map<List<u8>, List<List<u8>>>()
    var uri_to_canon_path = Map<List<u8>, path.PathBuf>()
    var uri_to_canon_uri = Map<List<u8>, List<u8>>()
    var uri_is_canonical = Map<List<u8>, bool>()
    var canon_uri_to_open = Map<List<u8>, List<u8>>()
    var cached_overrides = Map<path.PathBuf, List<u8>>()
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
            let changed_key = changed.as_slice().to_vec()
            let prev_path = if let present(cp) = uri_to_canon_path.get(changed_key) { present(cp.as_path().to_path_buf()) } else { none }
            let prev_uri = if let present(cu) = uri_to_canon_uri.get(changed_key) { present(cu.as_slice().to_vec()) } else { none }
            let was_canonical = if let present(ok) = uri_is_canonical.get(changed_key) { *ok } else { false }
            let (changed_path, changed_canon, is_canon) = if was_canonical, let present(cp) = prev_path.as_view(), let present(cu) = prev_uri.as_view() {
                (cp.as_path().to_path_buf(), cu.as_slice().to_vec(), true)
            } else {
                let (cp, ok) = try canonical_path_for_uri(changed.as_slice())
                let cu = uri_from_path(cp.as_os_str().as_bytes())
                (take cp, take cu, ok)
            }
            var migrated_old_uri: List<u8>? = none
            if let present(old_u) = prev_uri.as_view(), old_u.as_slice() != changed_canon.as_slice() {
                if let present(old_p) = prev_path.as_view() {
                    let _ = cached_overrides.remove(old_p.as_path().to_path_buf())
                }
                let _ = canon_uri_to_open.remove(old_u.as_slice().to_vec())
                let _ = own_diagnostics.remove(old_u.as_slice().to_vec())
                let _ = root_extra.remove(old_u.as_slice().to_vec())
                let _ = graph_deps.remove(old_u.as_slice().to_vec())
                migrated_old_uri = present(old_u.as_slice().to_vec())
            }
            if let present(doc) = session.document(changed.as_slice()) {
                let _ = uri_to_canon_path.insert(changed.as_slice().to_vec(), changed_path.as_path().to_path_buf())
                let _ = uri_to_canon_uri.insert(changed.as_slice().to_vec(), changed_canon.as_slice().to_vec())
                let _ = uri_is_canonical.insert(changed.as_slice().to_vec(), is_canon)
                let _ = canon_uri_to_open.insert(changed_canon.as_slice().to_vec(), changed.as_slice().to_vec())
                let _ = cached_overrides.insert(changed_path.as_path().to_path_buf(), doc.contents().to_vec())
            } else {
                let _ = uri_to_canon_path.remove(changed.as_slice().to_vec())
                let _ = uri_to_canon_uri.remove(changed.as_slice().to_vec())
                let _ = uri_is_canonical.remove(changed.as_slice().to_vec())
                var replacement: List<u8>? = none
                for open_k in uri_to_canon_uri.keys() {
                    if let present(open_cu) = uri_to_canon_uri.get(open_k),
                        open_cu.as_slice() == changed_canon.as_slice() {
                        replacement = present(open_k.as_slice().to_vec())
                        break
                    }
                }
                match take replacement {
                    present(alias_uri) => {
                        if let present(alias_doc) = session.document(alias_uri.as_slice()) {
                            let _ = cached_overrides.insert(changed_path.as_path().to_path_buf(), alias_doc.contents().to_vec())
                        }
                        let _ = canon_uri_to_open.insert(changed_canon.as_slice().to_vec(), take alias_uri)
                    },
                    none => {
                        let _ = canon_uri_to_open.remove(changed_canon.as_slice().to_vec())
                        let _ = cached_overrides.remove(changed_path.as_path().to_path_buf())
                    }
                }
            }
            var to_check = List<List<u8>>()
            to_check.push(changed_canon.as_slice().to_vec())
            for root_key in graph_deps.keys() {
                if root_key.as_slice() == changed_canon.as_slice() { continue }
                if !canon_uri_to_open.contains_key(root_key) { continue }
                if let present(deps) = graph_deps.get(root_key) {
                    for dep in deps.as_slice() {
                        if dep.as_slice() == changed_canon.as_slice() {
                            push_unique_uri(mut to_check, root_key.as_slice())
                            break
                        }
                    }
                }
            }
            var dirty_targets = List<List<u8>>()
            if let present(old_u) = migrated_old_uri.as_view() {
                push_unique_uri(mut dirty_targets, old_u.as_slice())
            }
            for target_canon in to_check.as_slice() {
                push_unique_uri(mut dirty_targets, target_canon.as_slice())
                if let present(prev_extra) = take root_extra.remove(target_canon.as_slice().to_vec()) {
                    for old_doc in prev_extra.as_slice() {
                        push_unique_uri(mut dirty_targets, old_doc.uri.as_slice())
                    }
                }
                let prev_graph_deps = match take graph_deps.remove(target_canon.as_slice().to_vec()) {
                    present(list) => take list,
                    none => List<List<u8>>()
                }
                if let present(client_uri) = canon_uri_to_open.get(target_canon), let present(document) = session.document(client_uri.as_slice()) {
                    let bytes = document.contents()
                    let target_path = if let present(cp) = uri_to_canon_path.get(client_uri) {
                        cp.as_path().to_path_buf()
                    } else {
                        let (cp, _) = try canonical_path_for_uri(client_uri.as_slice())
                        take cp
                    }
                    let (diagnostics, extra, deps, graph_loaded) = match take capture lsp_document_diagnostics(target_path.as_path(), bytes, library_dir, cached_overrides) {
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
                            let _ = graph_deps.insert(target_canon.as_slice().to_vec(), take deps)
                        }
                    } else if !prev_graph_deps.is_empty() {
                        let _ = graph_deps.insert(target_canon.as_slice().to_vec(), take prev_graph_deps)
                    }
                    let _ = own_diagnostics.insert(target_canon.as_slice().to_vec(), take diagnostics)
                    for doc in extra.as_slice() {
                        push_unique_uri(mut dirty_targets, doc.uri.as_slice())
                    }
                    if !extra.is_empty() {
                        let _ = root_extra.insert(target_canon.as_slice().to_vec(), take extra)
                    }
                } else {
                    let _ = own_diagnostics.remove(target_canon.as_slice().to_vec())
                }
            }
            for dirty_canon in dirty_targets.as_slice() {
                var merged = List<LspDiagnostic>()
                if let present(own) = own_diagnostics.get(dirty_canon) {
                    for d in own.as_slice() { push_unique_diagnostic(mut merged, d) }
                }
                var fallback_bytes = List<u8>()
                for root_key in root_extra.keys() {
                    if let present(docs) = root_extra.get(root_key) {
                        for doc in docs.as_slice() {
                            if doc.uri.as_slice() == dirty_canon.as_slice() {
                                if fallback_bytes.is_empty() { fallback_bytes = doc.bytes.as_slice().to_vec() }
                                for d in doc.items.as_slice() { push_unique_diagnostic(mut merged, d) }
                            }
                        }
                    }
                }
                if let present(client_uri) = canon_uri_to_open.get(dirty_canon), let present(document) = session.document(client_uri.as_slice()) {
                    let reply = lsp_diagnostics(client_uri.as_slice(), document, merged.as_slice())
                    let framed = frame_lsp_message(reply.as_slice())
                    try output.write_all(framed.as_slice())
                } else {
                    let publish_uri = if dirty_canon.as_slice() == changed_canon.as_slice() {
                        changed.as_slice()
                    } else { dirty_canon.as_slice() }
                    let child_lines = line_index(take fallback_bytes)
                    let reply = lsp_diagnostics(publish_uri, child_lines, merged.as_slice())
                    let framed = frame_lsp_message(reply.as_slice())
                    try output.write_all(framed.as_slice())
                }
            }
            try output.flush()
        }
    }
    session.exit_status()
}
