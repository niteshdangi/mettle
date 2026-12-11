// expect: [α][β][] <><é><>
import std.io

fn main(): i32 {
    for part in "α🚀β🚀".split('🚀') { io.print(f"[{part}]") }
    io.print(" ")
    for part in "é".split("") { io.print(f"<{part}>") }
    io.print("\n")
    0
}
