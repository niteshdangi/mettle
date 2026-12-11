// expect: [a][bb][][ccc] n=4
import std.io

fn main(): i32 {
    let s = "a,bb,,ccc"
    var n = 0usize
    for part in s.split(",") { io.print(f"[{part}]"); n += 1usize }
    io.print(f" n={n}\n")
    0
}
