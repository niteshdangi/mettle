import std.{ env, fs, io, path }
import std.ffi.os_str_from_text
import std.io.{ BufRead, Reader, Writer }
import alloc.vec.List
import alloc.hash_map.Map
import alloc.string.{ String, from_text }
import core.text.Text
import std.macros.format
import nylon_editor.{ LSP_HEADER_BYTES, LineIndex, LspDiagnostic, LspFrame, LspSession, frame_lsp_message, fs_path_from_uri, line_index, lsp_diagnostics, lsp_frame_extent, lsp_session, uri_from_path }
import nylon_syntax.{ NodeKind, parse }
import nylon_syntax.macros.Origin
import nylon_foundation.Span
import nylon_pipeline.{ borrow_error, CheckError, CompileError, LoweringError, ModuleLink, SourceFile, SourceModule, active_items, check_modules_with_detail, source_file }
import super.{ NYLON_VERSION, MacroSource, check_phase_name, diagnostic_help, phase_name, supported_target }
import super.diagnostic_names.describe_name
import super.diagnostic_codes

import super.sources.{ PackageSources, load_standalone_modules_with_overrides }

type DocumentDiagnostics {
    uri: List<u8>
    bytes: List<u8>
    items: List<LspDiagnostic>
}

fn push_lsp_issue_local(mut diagnostics: List<LspDiagnostic>, read bytes: [u8], span: Span,
    read phase: Text from static, read message: Text, related: Span? = none): Unit {
    let supplied = diagnostic_codes.canonical(phase)
    let code = if supplied.is_empty() { diagnostic_codes.lookup(phase, message) } else { supplied }
    push_lsp_message(mut diagnostics, bytes, span, code, with_help(message), related)
}

// The message shown for an issue, followed by the same help line the command line prints.
fn with_help(read message: Text): List<u8> {
    var shown = message.as_bytes().to_vec()
    let help = diagnostic_help(message)
    if !help.is_empty() {
        shown.push(b'\n')
        shown.extend_from_slice(help.as_bytes())
    }
    take shown
}

fn push_lsp_message(mut diagnostics: List<LspDiagnostic>, read bytes: [u8], span: Span,
    read phase: Text from static, take message: List<u8>, related: Span? = none): Unit {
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
    var location: (usize, usize)? = none
    if let present(at) = related, at.has_source() && at.source == span.source && at.begin < at.end &&
        at.begin != span.begin && (at.end as usize) <= bytes.len() {
        location = present((at.begin as usize, at.end as usize))
    }
    diagnostics.push(LspDiagnostic(begin, end, 1usize, read phase, take message, location))
}

// One-based line and column (in characters) of a byte offset.
fn line_column(read bytes: [u8], at: usize): (usize, usize) {
    let limit = if at < bytes.len() { at } else { bytes.len() }
    var line = 1usize
    var column = 1usize
    var i = 0usize
    while i < limit {
        let byte = bytes[i] as u8
        if byte == b'\n' {
            line += 1usize
            column = 1usize
        } else if (byte & 192u8) != 128u8 {
            column += 1usize
        }
        i += 1usize
    }
    (line, column)
}

fn push_lsp_issue(mut diagnostics: List<LspDiagnostic>, read bytes: [u8], span: Span,
    read phase: Text from static, read message: Text): Unit {
    let local_span = if span.source == 0u32 { span } else { Span(0u32, 0u32, 0u32) }
    push_lsp_issue_local(mut diagnostics, bytes, local_span, phase, message)
}

fn push_loaded_lsp_issue(mut root_diagnostics: List<LspDiagnostic>, mut extra: List<DocumentDiagnostics>,
    read loaded: PackageSources, read root_bytes: [u8], span: Span, read phase: Text from static, read message: Text, related: Span? = none): Unit {
    if span.source == 0u32 {
        push_lsp_issue_local(mut root_diagnostics, root_bytes, span, phase, message, related)
        return
    }
    let idx = span.source as usize
    if idx < loaded.sources.len() && loaded.sources[idx].file < loaded.paths.len() {
        let file = loaded.sources[idx].file
        let child_bytes = source_file(loaded.sources, idx).bytes.as_slice()
        let child_path = loaded.paths[file].source.as_os_str().as_bytes()
        let child_uri = uri_from_path(child_path)
        var child_diags = List<LspDiagnostic>()
        push_lsp_issue_local(mut child_diags, child_bytes, span, phase, message, related)
        extra.push(DocumentDiagnostics(take child_uri, child_bytes.to_vec(), take child_diags))
        // The open document also shows where its import failed, as "path:line:column: message".
        if loaded.paths[file].expansion.origins.is_empty() {
            let (line, column) = line_column(child_bytes, span.begin as usize)
            var shown = child_path.to_vec()
            let position = format(f":{line}:{column}: ")
            shown.extend_from_slice(position.as_bytes())
            shown.extend_from_slice(with_help(message).as_slice())
            push_lsp_message(mut root_diagnostics, root_bytes, Span(0u32, 0u32, 0u32), phase, take shown)
        }
        return
    }
    push_lsp_issue(mut root_diagnostics, root_bytes, span, phase, message)
}

// The message the command line prints for a check error: the checker's detail, else the
// described name, else the error's own message.
fn lsp_check_message(read loaded: PackageSources, error: CheckError, read detail: Text): String {
    if !detail.is_empty() { return from_text(detail) }
    let index = error.span.source as usize
    if index < loaded.sources.len() {
        var description = from_text("")
        describe_name(source_file(loaded.sources, index), error, mut description)
        if !description.is_empty() { return take description }
    }
    from_text(error.message())
}

// Replaces the body of the imported function holding `span` with `loop {}`, keeping every
// offset and line, so that checking again reports the next error in the imported files.
fn stub_failing_function(read loaded: PackageSources, span: Span, mut overrides: Map<path.PathBuf, List<u8>>): bool {
    let index = span.source as usize
    if index == 0usize || index >= loaded.sources.len() { return false }
    let file = loaded.sources[index].file
    if file == 0usize || file >= loaded.paths.len() { return false }
    if !loaded.paths[file].expansion.origins.is_empty() { return false }
    let source = source_file(loaded.sources, index)
    let bytes = source.bytes.as_slice()
    let at = span.begin as usize
    var found = false
    var body_begin = 0usize
    var body_end = 0usize
    for node in source.syntax.nodes.as_slice() {
        if !node.kind.is(NodeKind.Function) { continue }
        if (node.span.begin as usize) > at || (node.span.end as usize) <= at { continue }
        var c = node.children.begin as usize
        while c < node.children.end as usize {
            let child_index = source.syntax.children[c].index as usize
            let begin = source.syntax.nodes[child_index].span.begin as usize
            let end = source.syntax.nodes[child_index].span.end as usize
            if source.syntax.nodes[child_index].kind.is(NodeKind.Block) && begin <= at && at < end && (!found || begin > body_begin) {
                found = true
                body_begin = begin
                body_end = end
            }
            c += 1usize
        }
    }
    if !found || body_end > bytes.len() || body_end < body_begin + 2usize { return false }
    if bytes[body_begin] != b'{' || bytes[body_end - 1usize] != b'}' { return false }
    var text = bytes.to_vec()
    var i = body_begin + 1usize
    while i < body_end - 1usize {
        if text[i] != b'\n' && text[i] != b'\r' { text[i] = b' ' }
        i += 1usize
    }
    let stub = b"loop {}"
    var run = 0usize
    var placed = false
    i = body_begin + 1usize
    while i < body_end - 1usize {
        if text[i] == b'\n' || text[i] == b'\r' {
            run = 0usize
        } else {
            run += 1usize
            if run == stub.len() {
                let start = i + 1usize - stub.len()
                var k = 0usize
                while k < stub.len() {
                    text[start + k] = stub[k]
                    k += 1usize
                }
                placed = true
                break
            }
        }
        i += 1usize
    }
    if !placed { return false }
    let _ = overrides.insert(loaded.paths[file].source.as_path().to_path_buf(), take text)
    true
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

fn lsp_code(error: CheckError): read Text from static {
    diagnostic_codes.code(error.reason, check_phase_name(error.phase), error.message())
}

fn static_phase_name(read phase: Text): read Text from static {
    let code = diagnostic_codes.canonical(phase)
    if !code.is_empty() { return code }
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
    LspDiagnostic(d.begin, d.end, d.severity, static_phase_name(d.phase), d.message.as_slice().to_vec(), d.related)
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
    var local_overrides = Map<path.PathBuf, List<u8>>()
    for key in overrides.keys() {
        if let present(value) = overrides.get(key) {
            let _ = local_overrides.insert(key.as_path().to_path_buf(), value.as_slice().to_vec())
        }
    }
    var current = present(take parsed)
    var first = true
    var round = 0usize
    loop {
        let syntax = match take current {
            present(syntax) => take syntax,
            none => parse(bytes, 0u32)
        }
        current = none
        let items = match take capture active_items(bytes, syntax, features, true) {
            success(items) => take items,
            failure(error) => {
                if first {
                    push_lsp_issue(mut diagnostics, bytes, error.span, lsp_code(error), error.message())
                    return (take diagnostics, take extra, take dep_uris, false)
                }
                break
            }
        }
        let canonical = canonical_path.to_path_buf()
        let module_source = SourceModule(present(SourceFile(bytes.to_vec(), take syntax, List<(u32, usize)>())),
            0usize, Map<List<u8>, ModuleLink>(), 0usize, none, take items, 0u8)
        let expansion = MacroSource(List<u8>(), List<Origin>())
        let present(loaded) = take try load_standalone_modules_with_overrides(take canonical, take module_source, take expansion,
            features, library_dir, true, local_overrides, false, true) else {
            if first {
                push_lsp_issue(mut diagnostics, bytes, Span(0u32, 0u32, 0u32), "name", "could not load the document's module graph")
                return (take diagnostics, take extra, take dep_uris, false)
            }
            break
        }
        if first {
            for pi in 1usize..loaded.paths.len() {
                let p = loaded.paths[pi].source.as_os_str().as_bytes()
                if !p.is_empty() { dep_uris.push(uri_from_path(p)) }
            }
        }
        first = false
        var detail = from_text("")
        match capture check_modules_with_detail(loaded.sources, loaded.mounts, false, mut detail, loaded.libraries) {
            failure(CompileError.Check(error)) => {
                let message = lsp_check_message(loaded, error, detail.as_text())
                push_loaded_lsp_issue(mut diagnostics, mut extra, loaded, bytes, error.span, lsp_code(error), message.as_text(), error.related_span)
                round += 1usize
                if round >= 16usize { break }
                if !stub_failing_function(loaded, error.span, mut local_overrides) { break }
            },
            failure(CompileError.Lower(LoweringError.Unsupported(span, reason))) => {
                push_loaded_lsp_issue(mut diagnostics, mut extra, loaded, bytes, span, "feature", reason.message())
                break
            },
            failure(CompileError.Lower(LoweringError.Uninitialized(span, origin))) => {
                push_loaded_lsp_issue(mut diagnostics, mut extra, loaded, bytes, span, "N0003", "binding may have been moved", present(origin))
                break
            },
            failure(CompileError.Lower(LoweringError.Borrow(span, violation, origin))) => {
                let issue = borrow_error(span, violation, origin)
                push_loaded_lsp_issue(mut diagnostics, mut extra, loaded, bytes, span, lsp_code(issue), issue.message(), origin)
                break
            },
            failure(CompileError.Lower(LoweringError.BorrowGap(gap))) => {
                push_loaded_lsp_issue(mut diagnostics, mut extra, loaded, bytes, gap.span, "feature", "native borrow checking does not support this construct yet")
                break
            },
            failure(CompileError.Lower(_)) => {
                push_lsp_issue(mut diagnostics, bytes, Span(0u32, 0u32, 0u32), "internal", "native lowering verification failed")
                break
            },
            success(_) => { break }
        }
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
        let update = session.receive(body, NYLON_VERSION.as_bytes())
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
