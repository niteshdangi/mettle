import std.{ env, fs, io, path, process, sys }
import std.ffi.{ OsStr, cstring, os_str_from_text }
import std.io.{ Reader, Writer }
import std.macros.format
import alloc.vec.{ List, new }
import alloc.hash_map.Map
import alloc.string.{ String, from_text }
import core.clone.Clone
import core.text.Text
import nylon_backend_llvm.{ Target, hosted_target, target_named, target_triple }
import nylon_syntax.{ Kind, NodeKind, Parsed, SyntaxNode, Token, tokenize, parse, parse_expanded, node_name }
import nylon_syntax.macros.Origin
import nylon_syntax.reference_kind
import nylon_foundation.{ Phase, Diagnostics, SOURCE_BYTES, Span, invalid_utf8 }
import nylon_packages.{ ClearError, PackageError, PackageGraph, PackagePhase, ResolveOptions, ResolvedPackage, cache_root, clear_store, resolve_with }
import nylon_pipeline.{ CheckError, CheckPhase, CheckReason, borrow_error, CompileError, ReportedError, is_several_errors, LibraryRoot, LoweringError, ModuleLink, ModuleVisibility, SourceFile, SourceModule, active_items, check_modules, check_modules_reporting, check_modules_with_detail, compile_modules, compile_modules_with_detail, expand_modules, imported_module_candidates, library_references, module_declarations, prepare_test_functions, refresh_inline_items, shadows_library, source_file }
import nylon_syntax.inspect.{ InspectionError, project, project_recovered }

module diagnostic_codes;
module diagnostic_names;
module inspection;
module harness;
module native_ir;
module format_command;
module doc_command;
module lsp_command;
module lint_command;
module serve_command;
module host_tools;
module sources;
module artifacts;
module build_command;
module test_command;

import build_command.{ BuildCommand, run_build };
import sources.{ PackageSources, load_graph, load_single_graph, load_standalone_modules, mount_name, regular_source };
import format_command.run_fmt;
import doc_command.run_doc;
import lsp_command.run_lsp;
import lint_command.run_lint;
import serve_command.run_serve;
import test_command.run_test;

pub const NYLON_VERSION: read Text from static = "0.0.0"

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
        let code = diagnostic_codes.lookup(phase, message)
        io.eprint(f"error[{phase}] {begin}:{end} {message} [{code}]\n")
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
    read level: Text = "error", read supplied_code: Text = ""): Unit throws io.Error {
    let line = starts.as_slice().partition_point(fn(read start: usize): bool { start <= offset })
    let start = starts[line - 1usize]
    let end = if line < starts.len() { starts[line] - 1usize } else { bytes.len() }
    var column = 1usize
    for byte in bytes[start..offset] {
        if (byte & 192u8) != 128u8 { column += 1usize }
    }
    try out.write_path(source)
    if phase.is_empty() { try out.write_line(f":{line}:{column}: note: {message}") }
    else if level.as_bytes() == b"error" {
        let code = if supplied_code.is_empty() { diagnostic_codes.lookup(phase, message) } else { read supplied_code }
        try out.write_line(f":{line}:{column}: {level}[{phase}]: {message} [{code}]")
    } else { try out.write_line(f":{line}:{column}: {level}[{phase}]: {message}") }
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
    read origins: [Origin], at: usize, read phase: Text, read message: Text, read code: Text = ""): Unit throws io.Error {
    if !origins.is_empty() {
        let index = origins.partition_point(fn(read origin: Origin): bool { origin.start <= at })
        let origin = origins[index - 1usize]
        if let present(call) = origin.invocation, origin.spelling.source != call.source {
            try write_source_issue(mut out, display, original, starts, call.begin as usize, phase, message, "error", code)
            return
        }
        let offset = origin.spelling.begin as usize + if origin.spelling.begin == origin.spelling.end { 0usize } else { at - origin.start }
        try write_source_issue(mut out, display, original, starts, offset, phase, message, "error", code)
        if let present(call) = origin.invocation {
            if offset < call.begin as usize || offset >= call.end as usize {
                try write_source_issue(mut out, display, original, starts, call.begin as usize, "", "expanded from this macro invocation", "error")
            }
        }
    } else {
        try write_source_issue(mut out, display, original, starts, at, phase, message, "error", code)
    }
}

fn bytes_equal(read a: [u8], read b: [u8]): bool {
    if a.len() != b.len() { return false }
    var i = 0usize
    while i < a.len() {
        if a[i] != b[i] { return false }
        i += 1usize
    }
    true
}

fn bytes_starts_with(read haystack: [u8], read prefix: [u8]): bool {
    if prefix.len() > haystack.len() { return false }
    var i = 0usize
    while i < prefix.len() {
        if haystack[i] != prefix[i] { return false }
        i += 1usize
    }
    true
}

fn bytes_contains(read haystack: [u8], read needle: [u8]): bool {
    if needle.is_empty() { return true }
    if needle.len() > haystack.len() { return false }
    var i = 0usize
    let limit = haystack.len() - needle.len()
    while i <= limit {
        var j = 0usize
        while j < needle.len() && haystack[i + j] == needle[j] { j += 1usize }
        if j == needle.len() { return true }
        i += 1usize
    }
    false
}

fn diagnostic_help(read message: Text): read Text from static {
    let raw = message.as_bytes()
    if bytes_equal(raw, b"implementation blocks must start with `extend`") {
        "help: write `extend Type implements Interface`"
    } else if bytes_equal(raw, b"`let mut` is not valid syntax") {
        "help: use `var` for a mutable local binding"
    } else if bytes_equal(raw, b"unresolved or inaccessible type 'HashMap'") {
        "help: use `Map` for the hash-based key/value collection"
    } else if bytes_starts_with(raw, b"expected mut ") && bytes_contains(raw, b", found read ") {
        "help: this position requires a mutable view; pass `mut value`"
    } else if bytes_contains(raw, b"moves a non-copyable payload out of a viewed scrutinee") {
        "help: write `match take <expr>` to consume the payload"
    } else if bytes_equal(raw, b"unsatisfied interface obligation") {
        "help: add `extend` implementing the required interface"
    } else { "" }
}

fn write_diagnostic_help(mut out: Writer, read message: Text): Unit throws io.Error {
    let help = diagnostic_help(message)
    if !help.is_empty() { try out.write_line(f"{help}") }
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
        try write_diagnostic_help(mut out, issue.message)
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
        if name.same(std.ffi.os_str_from_text("nylon.pkg")) { return true }
    }
    source.is_dir()
}

fn report_read_error(read source: path.Path, read error: io.Error): i32 throws io.Error {
    var out = io.buf_writer(io.stderr())
    let message = error.message()
    try out.write("nylon: error[io]: cannot read ")
    try out.write_path(source)
    try out.write_line(f": {message} [N0866]")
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
    let code = diagnostic_codes.lookup(phase, message)
    try out.write_line(f":{begin}:{end}: error[{phase}]: {message} [{code}]")
    try out.flush()
    1
}

fn captured_format(phase: CheckPhase): bool {
    match phase {
        CheckPhase.CapturedFormat => true,
        _ => false
    }
}

fn check_phase_name(phase: CheckPhase): read Text from static {
    match phase {
        CheckPhase.Feature => "feature", CheckPhase.Lex => "lex", CheckPhase.Name => "name",
        CheckPhase.Type | CheckPhase.CapturedFormat => "type", CheckPhase.Signature => "signature", CheckPhase.Attribute => "attribute",
        CheckPhase.Macro => "macro", CheckPhase.Effects => "effects",
        CheckPhase.Region => "region",
        CheckPhase.Constant => "constant", CheckPhase.Parse => "parse", CheckPhase.Limit => "limit",
        CheckPhase.Unsafe => "unsafe",
        CheckPhase.Ownership => "ownership",
        CheckPhase.Assembly => "assembly",
        CheckPhase.Alignment => "alignment"
    }
}

fn write_check_error(mut out: Writer, read source: path.PathInput, read bytes: [u8], error: CheckError,
    read origins: [Origin], read detail: Text = ""): Unit throws io.Error {
    let phase = check_phase_name(error.phase)
    let canonical = capture fs.canonicalize(source)
    let display = match read canonical {
        success(resolved) => resolved.as_path(),
        failure(_) => source.as_path()
    }
    if captured_format(error.phase) {
        try write_mapped_issue(mut out, display, bytes, line_starts(bytes), origins, error.span.begin as usize,
            phase, "a closure cannot capture a 'format' parameter")
    }
    let message = if detail.is_empty() { error.message() } else { read detail }
    let code = diagnostic_codes.code(error.reason, phase, error.message())
    let starts = line_starts(bytes)
    try write_mapped_issue(mut out, display, bytes, starts, origins, error.span.begin as usize, phase, message, code)
    if let present(at) = error.related_span, at.has_source() && at.source == error.span.source &&
        at.begin != error.span.begin && at.begin < at.end && (origins.is_empty() && (at.end as usize) <= bytes.len()) {
        let note = match error.reason {
            CheckReason.UninitializedBinding => "this path may leave the binding uninitialized",
            CheckReason.MovedBinding => "ownership transferred here",
            CheckReason.ReadConflict | CheckReason.ExclusiveConflict => "conflicting borrow starts here",
            CheckReason.NameResolution => "first declaration here",
            _ => "related location"
        }
        try write_source_issue(mut out, display, bytes, starts, at.begin as usize, "", note)
    }
    try write_diagnostic_help(mut out, message)
}

fn report_check_error(read source: path.PathInput, read bytes: [u8], error: CheckError,
    read origins: [Origin], read detail: Text = ""): i32 throws io.Error {
    var out = io.buf_writer(io.stderr())
    try write_check_error(mut out, source, bytes, error, origins, detail)
    try out.flush()
    1
}

// The standard library used when --library-dir is not given: the nearest `library` directory
// holding `core` beside the compiler executable or above it, as for a source checkout or an
// installed toolchain. Empty when there is none, which mounts no libraries.
pub fn default_library_dir(): path.PathBuf {
    let executable = match take capture env.current_exe() {
        success(found) => found,
        failure(_) => { return path.path_from_text("").to_path_buf() }
    }
    var directory = match executable.parent() {
        present(parent) => parent.to_path_buf(),
        none => { return path.path_from_text("").to_path_buf() }
    }
    loop {
        let candidate = directory.join("library")
        if candidate.join("core").is_dir() { return candidate }
        let next = match directory.parent() {
            present(parent) => parent.to_path_buf(),
            none => { return path.path_from_text("").to_path_buf() }
        }
        directory = next
    }
}

fn standalone_function(read bytes: [u8], read syntax: Parsed, item: SyntaxNode): bool {
    if !item.kind.is(NodeKind.Function) { return false }
    for index in item.children.begin..item.children.end {
        let id = syntax.children[index as usize]
        let candidate = syntax.nodes[id.index as usize]
        if !candidate.kind.is(NodeKind.Name) { continue }
        let token = syntax.tokens[candidate.tokens.begin as usize]
        if let present(name) = token.identifier(bytes), name.as_slice() == b"main" { return true }
        return false
    }
    false
}

fn standalone_main(read loaded: PackageSources): bool {
    let file = source_file(loaded.sources, 0usize)
    let syntax = read file.syntax
    for active in loaded.sources[0usize].items.as_slice() {
        let item = syntax.nodes[active.id.index as usize]
        if standalone_function(file.bytes, syntax, item) { return true }
        if !item.kind.is(NodeKind.Foreign) { continue }
        for index in item.children.begin..item.children.end {
            let id = syntax.children[index as usize]
            let member = syntax.nodes[id.index as usize]
            if standalone_function(file.bytes, syntax, member) { return true }
            if !member.kind.is(NodeKind.Members) { continue }
            for position in member.children.begin..member.children.end {
                let child = syntax.children[position as usize]
                if standalone_function(file.bytes, syntax, syntax.nodes[child.index as usize]) { return true }
            }
        }
    }
    false
}

fn standalone_entry(read loaded: PackageSources, entryless: bool): bool {
    !entryless && standalone_main(loaded)
}

fn check_source(read source: path.Path, read features: List<String>, read library_dir: path.Path,
    debug_assertions: bool, report_gaps: bool, entryless: bool, target: Target): i32 throws io.Error {
    let present(loaded) = try load_single_graph(source, features, library_dir, debug_assertions, false, false, target) else { return 1 }
    try check_loaded(loaded, standalone_entry(loaded, entryless), report_gaps)
}

fn write_module_error(mut out: List<u8>, read loaded: PackageSources, index: usize, error: CheckError, read detail: Text = ""): Unit throws io.Error {
    if !error.span.has_source() {
        let message = if detail.is_empty() { error.message() } else { read detail }
        let phase = check_phase_name(error.phase)
        let code = diagnostic_codes.code(error.reason, phase, error.message())
        out.extend_from_slice(format(f"nylon: error[{phase}]: {message} [{code}]\n").as_text().as_bytes())
        return
    }
    let file = loaded.sources[index].file
    let path = read loaded.paths[file]
    let origins = path.expansion.origins.as_slice()
    let original = if origins.is_empty() { source_file(loaded.sources, file).bytes.as_slice() } else { path.expansion.bytes.as_slice() }
    if detail.is_empty() {
        var description = from_text("")
        diagnostic_names.describe_name(source_file(loaded.sources, file), error, mut description)
        if !description.is_empty() {
            let shown = error.at(diagnostic_names.owner_position(source_file(loaded.sources, file), error))
            try write_check_error(mut out, path.source.as_path(), original, shown, origins, description.as_text())
            if origins.is_empty(), let present(note) = diagnostic_names.binding_note(source_file(loaded.sources, file), error) {
                let at = note.0.begin as usize
                try write_source_issue(mut out, path.source.as_path(), original, line_starts(original), at, "", "declared immutable here")
                if note.1 {
                    let name = String.from_utf8_lossy(read original[at..note.0.end as usize])
                    try out.write_line(f"help: if this value should change, declare it with 'var {name}'")
                }
            }
            return
        }
    }
    // The catch-all feature errors name the construct the checker or lowering stopped at.
    if detail.is_empty() && generic_construct_message(error.message()) {
        let located = source_file(loaded.sources, file).bytes.as_slice()
        let limit = if (error.span.end as usize) < located.len() { error.span.end as usize } else { located.len() }
        var excerpt = List<u8>()
        var at = error.span.begin as usize
        while at < limit && excerpt.len() < 72usize {
            let byte = located[at]
            if byte == b'\n' || byte == b'\r' || byte == b'\t' { excerpt.push(b' ') }
            else if byte < 128u8 && byte >= 32u8 { excerpt.push(byte) }
            else { excerpt.push(b'?') }
            at += 1usize
        }
        if at < limit { excerpt.push(b'.'); excerpt.push(b'.'); excerpt.push(b'.') }
        var message = from_text(error.message())
        message.push_str(": `")
        message.push_str(alloc.string.from_utf8_lossy(excerpt.as_slice()).as_text())
        message.push_str("`")
        return try write_check_error(mut out, path.source.as_path(), original, error, origins, message.as_text())
    }
    try write_check_error(mut out, path.source.as_path(), original, error, origins, detail)
}

fn generic_construct_message(read message: Text): bool {
    message.as_bytes() == b"native semantic checking does not support this construct yet" ||
        message.as_bytes() == b"native lowering does not support this construct yet" ||
        message.as_bytes() == b"borrow checker cannot translate this construct yet"
}

fn report_module_error(read loaded: PackageSources, index: usize, error: CheckError, read detail: Text = ""): i32 throws io.Error {
    var sink = List<u8>()
    try write_module_error(mut sink, loaded, index, error, detail)
    var out = io.stderr()
    try out.write_all(sink.as_slice())
    try out.flush()
    1
}

fn write_internal_summary(mut out: List<u8>, read loaded: PackageSources, at: Span): Unit throws io.Error {
    let index = at.source as usize
    if index < loaded.sources.len() && index < loaded.paths.len() {
        let file = loaded.sources[index].file
        if file < loaded.sources.len() && file < loaded.paths.len() && loaded.sources[file].content.is_present() {
            let path = read loaded.paths[file]
            let origins = path.expansion.origins.as_slice()
            let original = if origins.is_empty() { source_file(loaded.sources, file).bytes.as_slice() }
                else { path.expansion.bytes.as_slice() }
            if (at.begin as usize) <= original.len() && (origins.is_empty() || origins[0usize].start <= (at.begin as usize)) {
                let canonical = capture fs.canonicalize(path.source.as_path())
                let display = match read canonical {
                    success(resolved) => resolved.as_path(),
                    failure(_) => path.source.as_path()
                }
                try write_mapped_issue(mut out, display, original, line_starts(original), origins, at.begin as usize, "internal",
                    "cached borrow summaries no longer match the program; clear the query cache and retry")
                return
            }
        }
    }
    out.extend_from_slice(b"nylon: error[internal]: cached borrow summaries no longer match the program; clear the query cache and retry [N0770]\n")
}

fn check_loaded(read loaded: PackageSources, executable: bool, report_gaps: bool): i32 throws io.Error {
    var detail = from_text("")
    var extra = List<ReportedError>()
    match take capture check_modules_reporting(loaded.sources, loaded.mounts, executable, mut detail, mut extra, loaded.libraries, report_gaps) {
        failure(error) => try report_compile_errors(loaded, error, detail.as_text(), extra),
        success(_) => 0
    }
}

fn write_compile_error(mut out: List<u8>, read loaded: PackageSources, error: CompileError, read detail: Text = ""): Unit throws io.Error {
    match error {
        CompileError.Check(error) => try write_module_error(mut out, loaded, error.span.source as usize, error, detail),
        CompileError.Lower(LoweringError.Unsupported(span, reason)) => try write_module_error(mut out, loaded, span.source as usize,
            CheckError(CheckPhase.Feature, span, reason.message())),
        CompileError.Lower(LoweringError.Invalid(error)) => {
            try write_module_error(mut out, loaded, error.span.source as usize, CheckError(CheckPhase.Feature, error.span, "internal compiler error: invalid IR"))
            let source = error.span.source
            let begin = error.span.begin
            let end = error.span.end
            let violation = error.violation as u32
            let line = format(f"nylon: error[internal]: invalid IR (violation {violation}, source {source}:{begin}..{end}) [N1753]\n")
            out.extend_from_slice(line.as_text().as_bytes())
        },
        CompileError.Lower(LoweringError.Inconsistent(span)) => {
            try write_module_error(mut out, loaded, span.source as usize, CheckError(CheckPhase.Feature, span, "internal compiler error: inconsistent lowering facts"))
            let source = span.source
            let begin = span.begin
            let end = span.end
            let line = format(f"nylon: error[internal]: inconsistent lowering facts at source {source}:{begin}..{end} [N1688]\n")
            out.extend_from_slice(line.as_text().as_bytes())
        },
        CompileError.Lower(LoweringError.DelayedBinding(span, repeated, path)) => {
            let message = if repeated { "cannot assign immutable binding more than once" } else { "binding may be uninitialized" }
            let reason = if repeated { CheckReason.ImmutableReassignment } else { CheckReason.UninitializedBinding }
            try write_module_error(mut out, loaded, span.source as usize, CheckError(CheckPhase.Type, span, message, reason).with_related(path))
        },
        CompileError.Lower(LoweringError.Borrow(span, violation, origin)) => try write_module_error(mut out, loaded, span.source as usize,
            borrow_error(span, violation, origin)),
        CompileError.Lower(LoweringError.BorrowGap(gap)) => try write_module_error(mut out, loaded, gap.span.source as usize,
            CheckError(CheckPhase.Feature, gap.span, "borrow checker cannot translate this construct yet")),
        CompileError.Lower(LoweringError.SummaryRemapMiss(at)) => {
            if let present(span) = at {
                try write_internal_summary(mut out, loaded, span)
            } else {
                out.extend_from_slice(b"nylon: error[internal]: cached borrow summaries no longer match the program; clear the query cache and retry [N0770]\n")
            }
        },
        CompileError.Lower(LoweringError.Uninitialized(span, at)) => try write_module_error(mut out, loaded, span.source as usize,
            CheckError(CheckPhase.Ownership, span, "binding may have been moved", CheckReason.MovedBinding).with_related(present(at)))
    }
}

fn report_compile_error(read loaded: PackageSources, error: CompileError, read detail: Text = ""): i32 throws io.Error {
    let sink = try format_compile_error(loaded, error, detail)
    var out = io.stderr()
    try out.write_all(sink.as_slice())
    try out.flush()
    1
}

// Reports the error that stopped compilation. When several errors were found, the error is the
// several_errors() marker and each error is reported from `extra` with its own detail.
fn report_compile_errors(read loaded: PackageSources, error: CompileError, read detail: Text,
    read extra: List<ReportedError>): i32 throws io.Error {
    let several = if let CompileError.Check(stopped) = error { is_several_errors(stopped) } else { false }
    var sink = List<u8>()
    if !several { try write_compile_error(mut sink, loaded, error, detail) }
    for index in 0usize..extra.len() {
        let shown = extra[index].error
        try write_module_error(mut sink, loaded, shown.span.source as usize, shown, extra[index].detail.as_text())
    }
    var out = io.stderr()
    try out.write_all(sink.as_slice())
    try out.flush()
    1
}

internal fn format_compile_error(read loaded: PackageSources, error: CompileError, read detail: Text = ""): List<u8> throws io.Error {
    var sink = List<u8>()
    try write_compile_error(mut sink, loaded, error, detail)
    take sink
}

fn check_graph(read graph: PackageGraph, read library_dir: path.Path, debug_assertions: bool, report_gaps: bool, target: Target): i32 throws io.Error {
    let present(loaded) = try load_graph(graph, library_dir, debug_assertions, false, false, target) else { return 1 }
    try check_loaded(loaded, !graph.packages[0].is_library, report_gaps)
}

fn check_input(read source: path.Path, read entry: Text, read options: ResolveOptions, package_options: bool,
    read library_dir: path.Path, debug_assertions: bool, report_gaps: bool, entryless: bool, target: Target): i32 throws io.Error {
    if !package_input(source) {
        if package_options {
            io.eprint("nylon: error[package]: --entry, --no-default-features, --registry, --locked, --offline and --frozen need a package directory or nylon.pkg [N0444]\n")
            return 2
        }
        return try check_source(source, options.features, library_dir, debug_assertions, report_gaps, entryless, target)
    }
    if entryless { return invalid_entryless() }
    if source.is_dir() { return try check_package(source, entry, options, library_dir, debug_assertions, report_gaps, target) }
    if let present(parent) = source.parent() {
        if !parent.as_os_str().is_empty() { return try check_package(parent, entry, options, library_dir, debug_assertions, report_gaps, target) }
    }
    try check_package(path.path_from_text("."), entry, options, library_dir, debug_assertions, report_gaps, target)
}

fn check_package(read directory: path.Path, read entry: Text, read options: ResolveOptions,
    read library_dir: path.Path, debug_assertions: bool, report_gaps: bool, target: Target): i32 throws io.Error {
    match take capture resolve_with(directory, entry, options) {
        success(graph) => { try check_graph(graph, library_dir, debug_assertions, report_gaps, target) },
        failure(error) => { try report_package_error(error) }
    }
}

fn check_usage(): i32 {
    io.eprint("usage: nylon check [INPUT] [--standalone] [--entryless|--no-entry] [--target TRIPLE] [--profile debug|release] [--library-dir PATH] [--entry NAME] [--features a,b] [--no-default-features] [--registry PATH] [--cache-dir PATH] [--locked|--offline|--frozen] [--report-gaps]\n")
    2
}

fn entryless_option(read value: OsStr): bool {
    value.same(os_str_from_text("--entryless")) || value.same(os_str_from_text("--no-entry"))
}

fn invalid_entryless(): i32 {
    io.eprint("nylon: error[package]: --entryless is only supported for standalone source files [N0448]\n")
    2
}

fn is_supported_target(read value: OsStr): bool {
    if let present(text) = value.to_str() { target_named(text).is_present() } else { false }
}

fn supported_target(read value: OsStr): bool {
    if is_supported_target(value) { return true }
    let triple = target_triple()
    io.eprint(f"nylon: error[feature]: unsupported target; native compilation supports {triple} and aarch64-unknown-linux-gnu [N2952]\n")
    false
}

fn selected_target(read value: OsStr): Target? {
    if let present(text) = value.to_str(), let present(target) = target_named(text) { return present(target) }
    let _ = supported_target(value)
    none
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
            for feature in value.split(',') {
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
    var target = hosted_target()
    var report_gaps = false
    var entryless = false
    var package = PackageFlags(none, ResolveOptions(), false)
    while position < args.len() {
        let arg = args[position].as_os_str()
        if entryless_option(arg) {
            if entryless { return check_usage() }
            entryless = true
        } else if arg.same(os_str_from_text("--library-dir")) {
            position += 1usize
            if position == args.len() || libraries.is_present() { return check_usage() }
            let bytes = args[position].as_os_str().as_bytes()
            if !bytes.is_empty() && bytes[0usize] == b'-' { return check_usage() }
            libraries = present(position)
        } else if arg.same(os_str_from_text("--target")) {
            position += 1usize
            if position == args.len() || target_selected { return check_usage() }
            let present(selected) = selected_target(args[position].as_os_str()) else { return 1 }
            target = selected
            target_selected = true
        } else if arg.same(os_str_from_text("--profile")) {
            position += 1usize
            if position == args.len() || debug.is_present() { return check_usage() }
            let profile = args[position].as_os_str()
            if profile.same(os_str_from_text("debug")) { debug = present(true) }
            else if profile.same(os_str_from_text("release")) { debug = present(false) }
            else { return check_usage() }
        } else if arg.same(os_str_from_text("--no-cache")) || arg.same(os_str_from_text("--explain")) {
            // Accepted for CLI parity with `nylon serve` resident checks.
        } else if arg.same(os_str_from_text("--report-gaps")) {
            if report_gaps { return check_usage() }
            report_gaps = true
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
    let source = if let present(selected) = input { path.path_from_os_str(args[selected].as_os_str()) }
        else { path.path_from_text(".") }
    let library_buf = if let present(index) = libraries { path.path_from_os_str(args[index].as_os_str()).to_path_buf() }
        else { default_library_dir() }
    let library_dir = library_buf.as_path()
    let entry = if let present(selected) = package.entry { args[selected].as_os_str().to_str().or_panic() } else { "main" }
    try check_input(source, entry, package.options, package.package_only, library_dir, debug.or(true), report_gaps, entryless, target)
}

fn load_build_input(read source: path.Path, read entry: Text, read options: ResolveOptions, read library_dir: path.Path,
    debug_assertions: bool, harness_build: bool = false, target: Target = hosted_target()): PackageSources? throws io.Error {
    var emits = List<String>()
    try load_build_input_emits(source, entry, options, library_dir, debug_assertions, mut emits, harness_build, target)
}

// Loads like `load_build_input` and also reports the package manifest's `emit` list.
fn load_build_input_emits(read source: path.Path, read entry: Text, read options: ResolveOptions, read library_dir: path.Path,
    debug_assertions: bool, mut emits: List<String>, harness_build: bool = false, target: Target = hosted_target()): PackageSources? throws io.Error {
    if package_input(source) {
        let directory = if source.is_dir() { source.to_path_buf() }
            else if let present(parent) = source.parent() {
                if parent.as_os_str().is_empty() { path.path_buf_from_text(".") } else { parent.to_path_buf() }
            } else { path.path_buf_from_text(".") }
        let graph = match take capture resolve_with(directory.as_path(), entry, options) {
            success(graph) => take graph,
            failure(error) => { let _ = try report_package_error(error); return none }
        }
        for emit in graph.emits.as_slice() { emits.push(from_text(emit.as_text())) }
        return try load_graph(graph, library_dir, debug_assertions, harness_build, false, target)
    }
    try load_single_graph(source, options.features, library_dir, debug_assertions, harness_build, false, target)
}

fn invalid_arguments(): i32 {
    io.eprint("nylon: invalid arguments; use --help\n")
    2
}

fn report_path_io(read source: path.Path, read action: Text, read reason: Text): Unit throws io.Error {
    var out = io.buf_writer(io.stderr())
    try out.write(f"nylon: error[io]: cannot {action} ")
    try out.write_path(source)
    if !reason.is_empty() { try out.write(f": {reason}") }
    try out.write(" [N0793]\n")
    try out.flush()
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
    let named = target.join("nylon-package-work.lock")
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
                io.eprint("nylon: error[io]: package target is a symlink [N2308]\n")
                return 1
            }
        },
        failure(error) => {
            if !error.kind().is(io.ErrorKind.NotFound) { throw error }
        }
    }
    let generated = target.join("nylon")
    match take capture fs.symlink_metadata(generated.as_path()) {
        success(metadata) => {
            if metadata.is_symlink() {
                io.eprint("nylon: error[io]: output directory is a symlink [N2283]\n")
                return 1
            }
        },
        failure(error) => {
            if error.kind().is(io.ErrorKind.NotFound) { return 0 }
            throw error
        }
    }
    let guard = if dry_run { none } else { present(try lock_package_work(target)) }
    if try fs.try_exists(generated) {
        var entries = try fs.read_dir(generated)
        while let present(entry) = take try entries.next_entry() {
            let filename = entry.file_name()
            let name = filename.as_os_str()
            let kind = try entry.file_type()
            if kind.is_symlink() || (!name.same(os_str_from_text("bin")) && !name.same(os_str_from_text("doc")) &&
                !name.same(os_str_from_text("out")) && !name.same(os_str_from_text("macros")) &&
                !name.same(os_str_from_text("package-work")) && !name.same(os_str_from_text("build-script")) &&
                !name.same(os_str_from_text("host")) && !name.same(os_str_from_text("targets")) &&
                !name.same(os_str_from_text("build-script.stdout"))) {
                io.eprint("nylon: error[io]: unexpected output entry [N2734]\n")
                return 1
            }
        }
        if !dry_run { try fs.remove_dir_all(generated) }
        let action = if dry_run { "would remove " } else { "removed " }
        var out = io.buf_writer(io.stdout())
        try out.write(f"nylon: {action}")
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
    if configured.is_present() {
        let present(root) = take cache_root(configured) else {
            io.eprint("nylon: error[io]: no cache directory (use --cache-dir or NYLON_CACHE_DIR) [N2209]\n")
            return 1
        }
        let usage = match take capture clear_store(root.as_path(), dry_run) {
            success(usage) => usage,
            failure(ClearError.Io(error)) => {
                let reason = error.message()
                io.eprint(f"nylon: error[io]: {reason} [N0468]\n")
                return 1
            },
            failure(ClearError.Busy) => {
                io.eprint("nylon: error[io]: cache store has live build leases [N0769]\n")
                return 1
            },
            failure(ClearError.Unexpected(entry)) => {
                var out = io.buf_writer(io.stderr())
                try out.write("nylon: error[io]: cache directory contains unexpected entry: ")
                try out.write_path(entry)
                try out.write(" [N0768]\n")
                try out.flush()
                return 1
            },
            failure(ClearError.NotStore) => {
                var out = io.buf_writer(io.stderr())
                try out.write("nylon: error[io]: ")
                try out.write_path(root)
                try out.write(" is not a nylon store in the native cache format; refusing to delete [N3010]\n")
                try out.flush()
                return 1
            }
        }
        let action = if dry_run { "would remove" } else { "removed" }
        let entries = usage.entries
        let blobs = usage.blobs
        let bytes = usage.bytes
        var out = io.buf_writer(io.stdout())
        try out.write("nylon: cache ")
        try out.write_path(root)
        try out.write_line(f": {action} {entries} entries, {blobs} blobs, {bytes} bytes")
        try out.flush()
        if input.is_none() { return 0 }
    }
    let source = if let present(selected) = input { path.path_from_os_str(args[selected].as_os_str()) }
        else { path.path_from_text(".") }
    if !source.is_dir() && !source.ends_with(path.path_from_text("nylon.pkg")) {
        io.eprint("nylon: error[io]: expected a package directory [N1460]\n")
        return 1
    }
    let directory = if source.is_dir() { source } else { source.parent().or_panic() }
    let target = directory.join("build")
    try clean_generated(target.as_path(), dry_run)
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

fn print_usage(): Unit {
    io.print("Usage: nylon <command> [options]\n")
    io.print("  nylon --explain CODE        Explain a diagnostic, e.g. N0001\n")
    io.print("\n")
    io.print("  nylon check [INPUT]         Check a file or package\n")
    io.print("  nylon build [INPUT] [-o FILE]  Compile a file or package\n")
    io.print("  nylon run [INPUT] [-- ARGS...]  Build and run a program\n")
    io.print("  nylon test [INPUT] [--doc]  Run tests and documentation examples\n")
    io.print("  nylon bench [INPUT]         Run benchmarks\n")
    io.print("  nylon fmt FILE... [--check]  Format files or check formatting\n")
    io.print("  nylon lint [INPUT]          Report lint diagnostics\n")
    io.print("  nylon doc [PATH...] [-o DIR]  Generate API documentation\n")
    io.print("  nylon clean [DIR] [--dry-run]  Remove package outputs\n")
    io.print("  --entryless (or --no-entry) suppresses entry selection for standalone check or non-executable build\n")
    io.print("\n")
    io.print("INPUT defaults to the current package. Use --cache-dir DIR with clean\n")
    io.print("to explicitly clear a cache. Use --version to print the compiler version.\n")
    io.print("Use nylon check --report-gaps to continue through independent lowering and borrow failures.\n")
}

fn run(): i32 throws io.Error {
    let args = env.args_os()
    if args.len() >= 2 && args[1].as_os_str().same(os_str_from_text("--explain")) {
        if args.len() != 3 {
            io.eprint("usage: nylon --explain CODE\n")
            return 2
        }
        let present(key) = args[2].as_os_str().to_str() else { return invalid_arguments() }
        let explanation = diagnostic_codes.explanation(key)
        if explanation.is_empty() {
            io.eprint(f"nylon: unknown diagnostic code '{key}'\n")
            return 2
        }
        io.print(f"{key}\n{explanation}\n")
        return 0
    }
    if args.len() == 2 && (args[1].as_os_str().same(os_str_from_text("--version")) ||
        args[1].as_os_str().same(os_str_from_text("-V"))) {
        io.print(f"nylon {NYLON_VERSION}\n")
        return 0
    }
    if args.len() == 2 && (args[1].as_os_str().same(os_str_from_text("--help")) ||
        args[1].as_os_str().same(os_str_from_text("-h"))) {
        print_usage()
        return 0
    }
    if args.len() == 3 && (args[2].as_os_str().same(os_str_from_text("--help")) ||
        args[2].as_os_str().same(os_str_from_text("-h"))) {
        if args[1].as_os_str().same(os_str_from_text("run")) {
            io.print("Usage: nylon run [INPUT] [options] [-- ARGS...]\n")
            io.print("Build and run an executable. Arguments after -- go to the program.\n")
            io.print("INPUT is a .ny file or package directory. It defaults to the current package.\n")
            io.print("  --profile debug|release   Select the build profile\n")
            io.print("  --target TRIPLE           Select the target platform\n")
            io.print("  --entry NAME              Select a package entry\n")
            io.print("  --features a,b            Enable package features\n")
            io.print("  --locked | --offline | --frozen   Control dependency resolution\n")
            io.print("Example: nylon run hello.ny -- Alice\n")
            return 0
        }
        if args[1].as_os_str().same(os_str_from_text("build")) {
            io.print("Usage: nylon build [INPUT] [options]\n")
            io.print("  -o FILE                   Write the artifact to FILE\n")
            io.print("  --emit KIND               executable, object, llvm, ir, static, shared or package\n")
            io.print("  --entryless               Skip entry selection for non-executable output\n")
            io.print("INPUT is a .ny file or package directory. It defaults to the current package.\n")
            io.print("  --profile debug|release   Select the build profile\n")
            io.print("  --target TRIPLE           Select the target platform\n")
            io.print("  --entry NAME              Select a package entry\n")
            io.print("  --features a,b            Enable package features\n")
            io.print("  --locked | --offline | --frozen   Control dependency resolution\n")
            io.print("Example: nylon build hello.ny -o hello\n")
            return 0
        }
    }
    if args.len() >= 2 && args[1].as_os_str().same(os_str_from_text("check")) {
        return try run_check(args)
    }
    if args.len() >= 2 && args[1].as_os_str().same(os_str_from_text("build")) {
        return try run_build(args, BuildCommand.Build)
    }
    if args.len() >= 2 && args[1].as_os_str().same(os_str_from_text("run")) {
        return try run_build(args, BuildCommand.Run)
    }
    if args.len() >= 2 && args[1].as_os_str().same(os_str_from_text("test")) {
        return try run_test(args)
    }
    if args.len() >= 2 && args[1].as_os_str().same(os_str_from_text("bench")) {
        return try run_build(args, BuildCommand.Bench)
    }
    if args.len() >= 2 && args[1].as_os_str().same(os_str_from_text("lint")) {
        return try run_lint(args)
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
    if args.len() >= 2 && args[1].as_os_str().same(os_str_from_text("serve")) {
        return try run_serve(args)
    }
    let syntax = args.len() == 3 && args[1].as_os_str().same(std.ffi.os_str_from_text("syntax"))
    let syntax_tree = args.len() == 3 && args[1].as_os_str().same(std.ffi.os_str_from_text("syntax-tree"))
    let tokens = args.len() == 3 && args[1].as_os_str().same(std.ffi.os_str_from_text("tokens"))
    if args.len() != 2 && !syntax && !syntax_tree && !tokens {
        io.eprint("nylon: invalid arguments; use --help\n")
        return 2
    }
    let source = path.path_from_os_str(args[if args.len() == 3 { 2usize } else { 1usize }].as_os_str())
    if (tokens || syntax) && package_input(source) {
        io.eprint("nylon: error[package]: only 'check', 'lint' and 'build' accept a package [N2254]\n")
        return 2
    }
    let loaded = match take capture load_source(source) {
        success(content) => take content,
        failure(error) => {
            if tokens || syntax { return try report_read_error(source, error) }
            throw error
        }
    }
    let present(bytes) = loaded else { io.eprint("error[limit] 0:0 source file must be smaller than 4 GiB [N2514]\n"); return 1 }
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
                        io.eprint("nylon: error[internal]: cannot inspect a valid native syntax tree [N0841]\n")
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
