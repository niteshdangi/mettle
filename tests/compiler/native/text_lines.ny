// expect: <one><two><><three> n=4
import std.io

fn main(): i32 {
    let s = "one\ntwo\n\nthree\n"
    var n = 0usize
    for line in s.lines() { io.print(f"<{line}>"); n += 1usize }
    io.print(f" n={n}\n")
    0
}
