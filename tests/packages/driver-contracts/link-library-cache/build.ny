import std.io.Error
import std.path.path_from_text

fn run(): i32 throws Error {
    let input = try std.fs.read_to_string(path_from_text("link.txt"))
    for library in input.as_text().lines() {
        if library.is_empty() { continue }
        std.io.print("nylon:link-lib=")
        std.io.print(library)
        std.io.print("\n")
    }
    std.io.print("nylon:rerun-if-changed=link.txt\n")
    std.io.print("nylon:reproducible\n")
    0
}

fn main(): i32 {
    match take capture run() { success(code) => code, failure(_) => 1 }
}
