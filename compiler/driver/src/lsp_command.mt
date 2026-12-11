import std.{ env, fs, io, path }
import std.ffi.os_str_from_text
import std.io.{ BufRead, Reader, Writer }
import alloc.vec.List
import alloc.hash_map.Map
import alloc.string.String
import core.text.Text
import mettle_editor.{ LSP_HEADER_BYTES, LspDiagnostic, LspFrame, frame_lsp_message, lsp_diagnostics, lsp_frame_extent, lsp_session, path_from_uri }
import mettle_syntax.parse
import mettle_syntax.macros.Origin
import mettle_foundation.Span
import mettle_pipeline.{ CompileError, LoweringError, ModuleLink, SourceFile, SourceModule, active_items, check_modules }
import super.{ METTLE_VERSION, MacroSource, check_phase_name, phase_name, supported_target }

import super.sources.load_standalone_modules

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
