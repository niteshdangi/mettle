// expect: (12)(345)(6) n=3
import std.io

fn main(): i32 {
    let s = "  12 345\t 6  "
    var n = 0usize
    for word in s.split_ascii_whitespace() { io.print(f"({word})"); n += 1usize }
    io.print(f" n={n}\n")
    0
}
