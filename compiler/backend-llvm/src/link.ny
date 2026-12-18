import std.env
import std.ffi.{ os_str_from_text, os_string_from_text }
import std.fs
import std.io
import std.macros.format
import std.path.{ Path, PathBuf, path_from_text }
import std.process.{ Child, ExitStatus, command }
import std.thread.available_parallelism
import alloc.string.{ String, from_text }
import alloc.vec.List
import nylon_types.target.{ Target, hosted_target }
pub import nylon_types.target.target_triple

pub copy enum OptLevel { Debug, Release }

pub enum LinkError {
    UnsupportedHost,
    UnsupportedTarget,
    Io(io.Error),
    Failed(ExitStatus)
}

fn absolute_path(read path: Path): PathBuf throws io.Error {
    if path.is_empty() { throw io.from_kind(io.ErrorKind.InvalidInput) }
    if path.is_absolute() { return path.to_path_buf() }
    let cwd = try env.current_dir()
    cwd.join(path)
}

// The compiler also runs the produced tools and executables, so the host must match the target for
// now. This is a host check, separate from the target the code is generated for.
fn require_target_host(): Unit throws LinkError {
    let target = hosted_target()
    if env.consts.OS.as_bytes() != target.host_os.as_bytes() || env.consts.ARCH.as_bytes() != target.host_arch.as_bytes() {
        throw LinkError.UnsupportedHost
    }
}

fn clang_command(read clang_path: Path, opt: OptLevel, target: Target): std.process.Command {
    var child = command(clang_path.as_os_str())
    child.arg_text("--no-default-config")
    child.arg_text("--driver-mode=g++")
    let triple = target.triple
    child.arg_text(format(f"--target={triple}").as_text())
    if target.is_aarch64(), let present(sysroot) = take env.var_os(os_str_from_text("NYLON_SYSROOT_AARCH64")) {
        child.arg_text("--sysroot")
        child.arg(sysroot.as_os_str())
    }
    child.arg_text("-Wno-override-module")
    match opt {
        OptLevel.Release => { child.arg_text("-O2") },
        OptLevel.Debug => {
            child.arg_text("-O1")
            child.arg_text("-Xclang")
            child.arg_text("-disable-llvm-passes")
        }
    }
    child
}

fn valid_link_library(read name: Text): bool {
    if name.is_empty() || name.as_bytes()[0] == b'-' { return false }
    for byte in name.as_bytes() {
        if !(b'a' <= byte && byte <= b'z') && !(b'A' <= byte && byte <= b'Z') &&
            !(b'0' <= byte && byte <= b'9') && byte != b'_' && byte != b'+' &&
            byte != b'.' && byte != b'-' { return false }
    }
    true
}

fn append_libraries(mut child: std.process.Command, read libraries: List<String>): Unit {
    for library in libraries.as_slice() {
        var flag = from_text("-l")
        flag.push_str(library.as_text())
        child.arg_text(flag.as_text())
    }
}

fn append_target_libraries(mut child: std.process.Command): Unit {
    // The bundled Clang can be invoked as clang, not clang++; pass the hosted runtime's
    // dependencies explicitly so C++ exceptions and libm operations resolve after the archive.
    child.arg_text("-lstdc++")
    child.arg_text("-lm")
}

// Debug modules at least this large are split and compiled in parallel.
const PARALLEL_CODEGEN_BYTES: u64 = 16777216u64

fn invoke_clang<region r>(read clang: Path, read input: Path, read output: Path,
    mode: ToolMode<region r>, opt: OptLevel, read libraries: List<String>, sanitize: bool, target: Target): ExitStatus throws io.Error {
    let input_path = try absolute_path(input)
    var inputs = List<PathBuf>()
    inputs.push(take input_path)
    try invoke_clang_inputs(clang, inputs, true, output, mode, opt, libraries, sanitize, target)
}

// Runs clang over IR inputs (`ir`) or over objects already compiled from them.
fn invoke_clang_inputs<region r>(read clang: Path, read inputs: List<PathBuf>, ir: bool, read output: Path,
    mode: ToolMode<region r>, opt: OptLevel, read libraries: List<String>, sanitize: bool, target: Target): ExitStatus throws io.Error {
    let clang_path = try absolute_path(clang)
    let output_path = try absolute_path(output)
    var child = clang_command(clang_path.as_path(), opt, target)
    if ir {
        child.arg_text("-x")
        child.arg_text("ir")
    }
    for input_position in 0usize..inputs.len() {
        child.arg(inputs[input_position].as_os_str())
    }
    match mode {
        ToolMode.Object => { child.arg_text("-c") },
        ToolMode.PicObject => {
            child.arg_text("-fPIC")
            child.arg_text("-c")
        },
        ToolMode.Shared(runtime) => {
            let runtime_path = try absolute_path(runtime)
            if !(try fs.metadata(runtime_path.as_path())).is_file() {
                throw io.from_kind(io.ErrorKind.InvalidInput)
            }
            let present(tool_dir) = clang_path.parent() else { throw io.from_kind(io.ErrorKind.InvalidInput) }
            let lld = tool_dir.join(path_from_text("ld.lld"))
            var linker = os_string_from_text("--ld-path=")
            linker.push(lld.as_os_str())
            child.arg_text("-fPIC")
            child.arg_text("-shared")
            child.arg_text("-fuse-ld=lld")
            child.arg(linker.as_os_str())
            child.arg_text("-Xlinker")
            child.arg(runtime_path.as_os_str())
            child.arg_text("-pthread")
        },
        ToolMode.Executable(runtime) => {
            let runtime_path = try absolute_path(runtime)
            if !(try fs.metadata(runtime_path.as_path())).is_file() {
                throw io.from_kind(io.ErrorKind.InvalidInput)
            }
            let present(tool_dir) = clang_path.parent() else { throw io.from_kind(io.ErrorKind.InvalidInput) }
            let lld = tool_dir.join(path_from_text("ld.lld"))
            var linker = os_string_from_text("--ld-path=")
            linker.push(lld.as_os_str())
            child.arg_text("-fuse-ld=lld")
            child.arg(linker.as_os_str())
            child.arg_text("-Xlinker")
            child.arg(runtime_path.as_os_str())
            child.arg_text("-pthread")
        }
    }
    if sanitize {
        match mode {
            ToolMode.Shared(_) | ToolMode.Executable(_) => { child.arg_text("-fsanitize=undefined") },
            _ => {}
        }
    }
    append_libraries(mut child, libraries)
    match mode {
        ToolMode.Shared(_) | ToolMode.Executable(_) => append_target_libraries(mut child),
        _ => {}
    }
    child.arg_text("-o")
    child.arg(output_path.as_os_str())
    try child.status()
}

copy enum ToolMode<region r> { Object, PicObject, Shared(read Path from r), Executable(read Path from r) }

fn run_clang<region r>(read clang: Path, read input: Path, read output: Path, mode: ToolMode<region r>,
    opt: OptLevel, read libraries: List<String>, sanitize: bool, target: Target): Unit throws LinkError {
    try require_target_host()
    let linking = match mode {
        ToolMode.Shared(_) => true,
        ToolMode.Executable(_) => true,
        _ => false
    }
    if linking {
        if !target.native() { throw LinkError.UnsupportedTarget }
        for library in libraries.as_slice() {
            if !valid_link_library(library.as_text()) { throw LinkError.Io(io.from_kind(io.ErrorKind.InvalidInput)) }
        }
    }
    let debug = match opt { OptLevel.Debug => true, OptLevel.Release => false }
    if linking && debug {
        if let success(meta) = take capture fs.metadata(input), meta.len() >= PARALLEL_CODEGEN_BYTES {
            return try link_in_parts(clang, input, output, mode, opt, libraries, sanitize, target)
        }
    }
    match take capture invoke_clang(clang, input, output, mode, opt, libraries, sanitize, target) {
        success(status) => {
            if !status.succeeded() { throw LinkError.Failed(status) }
        },
        failure(error) => { throw LinkError.Io(take error) }
    }
}

fn io_failure<T>(take result: Outcome<T, io.Error>): T throws LinkError {
    match take result {
        success(value) => take value,
        failure(error) => throw LinkError.Io(take error)
    }
}

fn require_success(status: ExitStatus): Unit throws LinkError {
    if !status.succeeded() { throw LinkError.Failed(status) }
}

// Code generation of one large module runs on a single core. Debug builds split
// the module with llvm-split, compile the parts in parallel and link the objects;
// release builds keep one module so optimization sees the whole program.
fn link_in_parts<region r>(read clang: Path, read input: Path, read output: Path,
    mode: ToolMode<region r>, opt: OptLevel, read libraries: List<String>, sanitize: bool, target: Target): Unit throws LinkError {
    let clang_path = try io_failure(take capture absolute_path(clang))
    let input_path = try io_failure(take capture absolute_path(input))
    let present(tool_dir) = clang_path.parent() else { throw LinkError.Io(io.from_kind(io.ErrorKind.InvalidInput)) }
    let splitter = tool_dir.join(path_from_text("llvm-split"))
    let present(work) = input_path.parent() else { throw LinkError.Io(io.from_kind(io.ErrorKind.InvalidInput)) }
    let parts = work.join(path_from_text("codegen-parts"))
    try io_failure(take capture fs.create_dir_all(parts.as_path()))
    var workers = available_parallelism()
    if workers == 0usize { workers = 1usize }
    // Several parts per worker keep the cores busy when one part is slow.
    let count = workers * 4usize
    let prefix = parts.join(path_from_text("part"))
    var split = command(splitter.as_os_str())
    split.arg_text("-j")
    split.arg_text(format(f"{count}").as_text())
    split.arg_text("-o")
    split.arg(prefix.as_os_str())
    split.arg(input_path.as_os_str())
    try require_success(try io_failure(take capture split.status()))
    var objects = List<PathBuf>()
    var children = List<Child>()
    var finished = 0usize
    for part in 0usize..count {
        let source = parts.join(path_from_text(format(f"part{part}").as_text()))
        let object = parts.join(path_from_text(format(f"part{part}.o").as_text()))
        var compile = clang_command(clang_path.as_path(), opt, target)
        compile.arg_text("-x")
        compile.arg_text("ir")
        compile.arg(source.as_os_str())
        compile.arg_text("-c")
        compile.arg_text("-o")
        compile.arg(object.as_os_str())
        children.push(try io_failure(take capture compile.spawn()))
        objects.push(take object)
        if children.len() - finished >= workers {
            try require_success(try io_failure(take capture children[finished].wait()))
            finished += 1usize
        }
    }
    while finished < children.len() {
        try require_success(try io_failure(take capture children[finished].wait()))
        finished += 1usize
    }
    let status = try io_failure(take capture invoke_clang_inputs(clang_path.as_path(), objects, false, output, mode, opt, libraries, sanitize, target))
    let _ = capture fs.remove_dir_all(parts.as_path())
    try require_success(status)
}

pub fn compile_object(read clang: Path, read input: Path, read output: Path, opt: OptLevel = OptLevel.Debug, target: Target = hosted_target()): Unit throws LinkError {
    try run_clang(clang, input, output, ToolMode.Object, opt, List<String>(), false, target)
}

pub fn compile_static_library(read clang: Path, read input: Path, read output: Path, opt: OptLevel = OptLevel.Debug, target: Target = hosted_target()): Unit throws LinkError {
    try require_target_host()
    let output_path = match take capture absolute_path(output) {
        success(p) => take p,
        failure(error) => throw LinkError.Io(take error)
    }
    let parent = match output_path.parent() {
        present(p) => p,
        none => path_from_text(".")
    }
    let obj_path = parent.join(path_from_text("static-member.o"))
    try run_clang(clang, input, obj_path.as_path(), ToolMode.Object, opt, List<String>(), false, target)
    let clang_path = match take capture absolute_path(clang) {
        success(p) => take p,
        failure(error) => throw LinkError.Io(take error)
    }
    let ar_path = if let present(tool_dir) = clang_path.parent() {
        let candidate = tool_dir.join(path_from_text("llvm-ar"))
        if let success(meta) = take capture fs.metadata(candidate.as_path()), meta.is_file() {
            take candidate
        } else { path_from_text("ar").to_path_buf() }
    } else { path_from_text("ar").to_path_buf() }
    var ar = command(ar_path.as_os_str())
    ar.arg_text("rcs")
    ar.arg(output_path.as_os_str())
    ar.arg(obj_path.as_os_str())
    let status = match take capture ar.status() {
        success(s) => s,
        failure(error) => {
            let _ = capture fs.remove_file(obj_path.as_path())
            throw LinkError.Io(take error)
        }
    }
    let _ = capture fs.remove_file(obj_path.as_path())
    if !status.succeeded() { throw LinkError.Failed(status) }
}

pub fn compile_shared_library(read clang: Path, read input: Path, read output: Path,
    read runtime: Path, opt: OptLevel = OptLevel.Debug, read libraries: List<String> = List<String>(), sanitize: bool = false, target: Target = hosted_target()): Unit throws LinkError {
    try run_clang(clang, input, output, ToolMode.Shared(read runtime), opt, libraries, sanitize, target)
}

pub fn link_executable(read clang: Path, read input: Path, read output: Path,
    read runtime: Path, opt: OptLevel = OptLevel.Debug, read libraries: List<String> = List<String>(), sanitize: bool = false, target: Target = hosted_target()): Unit throws LinkError {
    try run_clang(clang, input, output, ToolMode.Executable(read runtime), opt, libraries, sanitize, target)
}

pub fn link_executable_with_libraries(read clang: Path, read input: Path, read output: Path,
    read runtime: Path, read libraries: List<String>, opt: OptLevel = OptLevel.Debug, sanitize: bool = false, target: Target = hosted_target()): Unit throws LinkError {
    try link_executable(clang, input, output, runtime, opt, libraries, sanitize, target)
}
