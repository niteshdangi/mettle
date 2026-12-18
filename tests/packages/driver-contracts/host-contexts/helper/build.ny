@cfg(feature = "host")
fn generated(): read Text from static { "pub fn value(): i32 { 99 }\n" }
@cfg(not(feature = "host"))
fn generated(): read Text from static { "pub fn value(): i32 { 1 }\n" }

fn run(): i32 throws std.io.Error {
    let present(directory) = std.env.var_os(std.ffi.os_str_from_text("NYLON_OUT_DIR")) else { return 1 }
    let output = std.path.path_from_os_str(directory.as_os_str()).join("context.ny")
    try std.fs.write(output, generated().as_bytes())
    std.io.print("nylon:module=host_context=context.ny\n")
    std.io.print("nylon:feature=helper_ready\n")
    0
}

fn main(): i32 {
    match take capture run() { success(code) => code, failure(_) => 1 }
}
