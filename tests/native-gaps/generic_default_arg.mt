// expect: 7 detail=[] 8 detail=[d]
import std.io

fn report<T: core.fmt.Display>(read value: T, read detail: Text = ""): i32 {
    io.print(f"{value} detail=[{detail}] ")
    0
}

fn main(): i32 {
    let _ = report(7u32)
    let _ = report(8u32, "d")
    io.print("\n")
    0
}
