import super.diagnostic_codes
import std.{ env, fs, io, path }
import std.ffi.os_str_from_text
import std.io.Writer
import std.macros.format
import alloc.vec.List
import nylon_editor.{ FormatError, format_command_source }
import nylon_syntax.macros.Origin
import super.{ invalid_arguments, load_source, report_path_io, report_source }

import super.artifacts.{ create_work_directory, remove_work_directory }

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
            io.eprint("nylon: error[limit]: source exceeds the source byte limit [N2511]\n")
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
            let code = diagnostic_codes.lookup("format", reason)
            io.eprint(f"nylon: error[format]: {reason} [{code}]\n")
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
    try out.write("nylon: formatted ")
    try out.write_path(source)
    try out.write("\n")
    try out.flush()
    0
}

pub parent fn run_fmt(read args: env.ArgsOs): i32 throws io.Error {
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
