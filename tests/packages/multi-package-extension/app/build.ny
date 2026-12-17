import std.io.Error
import std.path.path_from_text

fn run(): i32 throws Error {
    let spec = try std.fs.read_bytes(path_from_text("spec.txt"))
    try std.fs.write(path_from_text("build/nylon/out/generated.ny"), spec.as_slice())
    std.io.print("nylon:module=generated=generated.ny\n")
    std.io.print("nylon:feature=generated\n")
    std.io.print("nylon:rerun-if-changed=spec.txt\n")
    std.io.print("nylon:reproducible\n")
    0
}

fn main(): i32 {
    let r = capture run()
    match take r { success(code) => code, failure(e) => 1 }
}
