import std.env
import std.ffi.os_string_from_text
import std.fs
import std.io
import std.path.{ Path, PathBuf, path_from_text }
import std.process.{ ExitStatus, command }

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
    mode: ToolMode<region r>): ExitStatus throws io.Error {
    let clang_path = try absolute_path(clang)
    let input_path = try absolute_path(input)
    let output_path = try absolute_path(output)
    var child = command(clang_path.as_os_str())
    child.arg_text("--no-default-config")
    child.arg_text("--driver-mode=g++")
    child.arg_text("--target=x86_64-unknown-linux-gnu")
    child.arg_text("-Wno-override-module")
    child.arg_text("-O1")
    child.arg_text("-Xclang")
    child.arg_text("-disable-llvm-passes")
    child.arg_text("-x")
    child.arg_text("ir")
    child.arg(input_path.as_os_str())
    match mode {
        ToolMode.Object => { child.arg_text("-c") },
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

copy enum ToolMode<region r> { Object, Executable(read Path from r) }

fn run_clang<region r>(read clang: Path, read input: Path, read output: Path, mode: ToolMode<region r>): Unit throws LinkError {
    if env.consts.OS != "linux" || env.consts.ARCH != "x86_64" {
        throw LinkError.UnsupportedHost
    }
    match take capture invoke_clang(clang, input, output, mode) {
        success(status) => {
            if !status.succeeded() { throw LinkError.Failed(status) }
        },
        failure(error) => { throw LinkError.Io(take error) }
    }
}

pub fn compile_object(read clang: Path, read input: Path, read output: Path): Unit throws LinkError {
    try run_clang(clang, input, output, ToolMode.Object)
}

pub fn link_executable(read clang: Path, read input: Path, read output: Path,
    read runtime: Path): Unit throws LinkError {
    try run_clang(clang, input, output, ToolMode.Executable(read runtime))
}
