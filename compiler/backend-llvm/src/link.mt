import std.env
import std.ffi.os_string_from_text
import std.fs
import std.io
import std.path.{ Path, PathBuf, path_from_text }
import std.process.{ ExitStatus, command }

pub copy enum OptLevel { Debug, Release }

pub enum LinkError {
    UnsupportedHost,
    Io(io.Error),
    Failed(ExitStatus)
}

fn absolute_path(read path: Path): PathBuf throws io.Error {
    if path.is_empty() { throw io.from_kind(io.ErrorKind.InvalidInput) }
    if path.is_absolute() { return path.to_path_buf() }
    let cwd = try env.current_dir()
    cwd.join(path)
}

fn invoke_clang<region r>(read clang: Path, read input: Path, read output: Path,
    mode: ToolMode<region r>, opt: OptLevel): ExitStatus throws io.Error {
    let clang_path = try absolute_path(clang)
    let input_path = try absolute_path(input)
    let output_path = try absolute_path(output)
    var child = command(clang_path.as_os_str())
    child.arg_text("--no-default-config")
    child.arg_text("--driver-mode=g++")
    child.arg_text("--target=x86_64-unknown-linux-gnu")
    child.arg_text("-Wno-override-module")
    match opt {
        OptLevel.Release => { child.arg_text("-O2") },
        OptLevel.Debug => {
            child.arg_text("-O1")
            child.arg_text("-Xclang")
            child.arg_text("-disable-llvm-passes")
        }
    }
    child.arg_text("-x")
    child.arg_text("ir")
    child.arg(input_path.as_os_str())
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
    child.arg_text("-o")
    child.arg(output_path.as_os_str())
    try child.status()
}

copy enum ToolMode<region r> { Object, PicObject, Shared(read Path from r), Executable(read Path from r) }

fn run_clang<region r>(read clang: Path, read input: Path, read output: Path, mode: ToolMode<region r>, opt: OptLevel): Unit throws LinkError {
    if env.consts.OS != "linux" || env.consts.ARCH != "x86_64" {
        throw LinkError.UnsupportedHost
    }
    match take capture invoke_clang(clang, input, output, mode, opt) {
        success(status) => {
            if !status.succeeded() { throw LinkError.Failed(status) }
        },
        failure(error) => { throw LinkError.Io(take error) }
    }
}

pub fn compile_object(read clang: Path, read input: Path, read output: Path, opt: OptLevel = OptLevel.Debug): Unit throws LinkError {
    try run_clang(clang, input, output, ToolMode.Object, opt)
}

pub fn compile_static_library(read clang: Path, read input: Path, read output: Path, opt: OptLevel = OptLevel.Debug): Unit throws LinkError {
    if env.consts.OS != "linux" || env.consts.ARCH != "x86_64" {
        throw LinkError.UnsupportedHost
    }
    let output_path = match take capture absolute_path(output) {
        success(p) => take p,
        failure(error) => throw LinkError.Io(take error)
    }
    let parent = match output_path.parent() {
        present(p) => p,
        none => path_from_text(".")
    }
    let obj_path = parent.join(path_from_text("static-member.o"))
    try run_clang(clang, input, obj_path.as_path(), ToolMode.Object, opt)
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
    read runtime: Path, opt: OptLevel = OptLevel.Debug): Unit throws LinkError {
    try run_clang(clang, input, output, ToolMode.Shared(read runtime), opt)
}

pub fn link_executable(read clang: Path, read input: Path, read output: Path,
    read runtime: Path, opt: OptLevel = OptLevel.Debug): Unit throws LinkError {
    try run_clang(clang, input, output, ToolMode.Executable(read runtime), opt)
}
