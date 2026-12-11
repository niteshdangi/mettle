// expect: x.txt:7 detail=[] x.txt:8 detail=[d]
import std.io
import std.path.{ PathInput, path_from_text }

fn report(read source: PathInput, line: u32, read detail: Text = ""): i32 {
    let p = std.path.Path.new(source)
    io.print(f"{p.display()}:{line} detail=[{detail}] ")
    0
}

fn main(): i32 {
    let _ = report(path_from_text("x.txt"), 7u32)
    let _ = report(path_from_text("x.txt"), 8u32, "d")
    io.print("\n")
    0
}
