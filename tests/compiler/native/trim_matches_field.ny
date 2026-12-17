// expect: trim=[x y]
import std.io
import alloc.string.{ String, from_text }

type Holder { name: String }

fn main(): i32 {
    let t = Holder(from_text("  x y  "))
    let trimmed = t.name.as_text().trim_matches(' ')
    io.print(f"trim=[{trimmed}]\n")
    0
}
